; pyo/uniontype.asm - types.UnionType: `int | None` as an object
;
; Implements types.UnionType, entered through type's nb_or slot.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"

extern ap_strcmp
extern ga_emit_name
extern generic_alias_new
extern generic_alias_type
extern obj_decref
extern obj_incref
extern set_exception
extern str_new_heap
extern union_type
section .text


;; ============================================================================
;; union_type_or(rdi = the left Value, rsi = the right Value)
;;   -> (rax = a UnionType, rdx = heap ptr), or a NULL Value when the pair is
;;      not unionable
;; Fails: 0?
;;
;; types.UnionType -- what `int | str` evaluates to (PEP 604).
;; types.py takes UnionType from `type(int | str)`.  Represented as a
;; GenericAlias-shaped record whose args are the operand tuple; the repr is
;; the pipe form rather than the bracket form.
;; ============================================================================
UTO_LIST  equ 8         ; the member list being accumulated
UTO_LEFT  equ 16
UTO_RIGHT equ 24
UTO_RES   equ 32        ; the union, across the args tuple's release
UTO_FRAME equ 32            ; + 4 pushes = 64, 16-aligned

DEF_FUNC union_type_or, UTO_FRAME
    ; nb_or(left, right) -> UnionType, for type | type
    push rbx
    push r12
    push r13
    push r14
    mov [rbp - UTO_LEFT], rdi
    mov [rbp - UTO_RIGHT], rsi

    ; both sides must be types (or an existing union, or None)
    call union_operand_ok       ; rdi = left
    test eax, eax
    jz .uto_notimpl
    mov rdi, [rbp - UTO_RIGHT]
    call union_operand_ok
    test eax, eax
    jz .uto_notimpl

    ; Flatten and deduplicate the members into __args__ so `int | str | float`
    ; produces a flat tuple rather than nested unions, and union_richcompare
    ; treats `(int|str|float) == (float|str|int)` as equal.
    extern list_new
    xor edi, edi
    call list_new
    mov rbx, rax
    mov [rbp - UTO_LIST], rax

    mov rdi, [rbp - UTO_LEFT]
    call .uto_add_operand
    mov rdi, [rbp - UTO_RIGHT]
    call .uto_add_operand

    ; int | int is int: a union of one member is that member.
    cmp qword [rbx + PyListObject.ob_size], 1
    jne .uto_build
    mov rax, [rbx + PyListObject.ob_item]
    mov r12, [rax]
    INCREF_V r12, rcx
    mov rdi, rbx
    call obj_decref
    mov rax, r12
    jmp .uto_return

.uto_build:
    mov rdi, [rbx + PyListObject.ob_size]
    extern tuple_new
    call tuple_new
    mov r12, rax                ; the member tuple
    mov r13, [rbx + PyListObject.ob_item]
    mov r14, [r12 + PyTupleObject.ob_item]
    xor ecx, ecx
.uto_copy:
    cmp rcx, [rbx + PyListObject.ob_size]
    jge .uto_copied
    mov rax, [r13 + rcx * 8]
    mov [r14 + rcx * 8], rax
    push rcx
    INCREF_V rax, rcx
    pop rcx
    inc rcx
    jmp .uto_copy

.uto_copied:
    mov rdi, rbx
    call obj_decref             ; the accumulator; the tuple owns the members

    xor edi, edi                ; no origin
    mov rsi, r12
    call generic_alias_new
    lea rcx, [rel union_type]
    mov [rax + PyObject.ob_type], rcx
    mov [rbp - UTO_RES], rax
    mov rdi, r12
    call obj_decref             ; generic_alias_new took its own ref
    mov rax, [rbp - UTO_RES]

.uto_return:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.uto_notimpl:
    xor eax, eax
    xor edx, edx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.uto_raised:
    ; A member's __eq__ raised -- a metaclass can define one.  This is
    ; reached from one or two subroutine calls down, so rsp is put back where
    ; the body keeps it (the frame and the four pushes) before the accumulator
    ; is released; (0, 0) with the exception pending is a binary slot's error.
    lea rsp, [rbp - UTO_FRAME - 32]
    mov rdi, rbx
    call obj_decref
    jmp .uto_notimpl

;; .uto_add_operand(rdi = one operand Value) -- add what it contributes to the
;; list in rbx.  A union contributes its members; anything else contributes
;; itself.  Uses r13 and r14.
.uto_add_operand:
    ; None stands for NoneType inside a union, which is what makes
    ; (None | int) == (int | type(None)) true, as it is in CPython.
    LOAD_NONE rcx
    cmp rdi, rcx
    jne .uto_ao_typed
    extern none_type
    lea rdi, [rel none_type]
.uto_ao_typed:
    V_TEST_PTR rdi, rax
    ja .uto_ao_one
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel union_type]
    cmp rax, rcx
    jne .uto_ao_one

    mov r13, [rdi + PyGenericAliasObject.ga_args]
    xor r14d, r14d
.uto_ao_loop:
    cmp r14, [r13 + PyTupleObject.ob_size]
    jge .uto_ao_spliced
    mov rax, [r13 + PyTupleObject.ob_item]
    mov rdi, [rax + r14 * 8]
    call .uto_ao_one            ; already flat and already normalised
    inc r14
    jmp .uto_ao_loop
.uto_ao_spliced:
    ret

;; .uto_ao_one(rdi = one member) -- append it unless an equal one is there.
.uto_ao_one:
    push rdi
    mov rsi, rdi
    mov rdi, rbx
    extern list_contains
    call list_contains
    ERR_M1 .uto_raised
    pop rdi
    test eax, eax
    jnz .uto_ao_one_done        ; int | int, and (int|str) | str
    mov rsi, rdi
    mov rdi, rbx
    extern list_append
    call list_append          ; err: a list built here is not being sorted
.uto_ao_one_done:
    ret
END_FUNC union_type_or

;; ============================================================================
;; union_getattr(rdi = self, rsi = name) -> (rax = payload, rdx = tag)
;;
;; A union is a GenericAlias-shaped record, but it is not one: it has no
;; origin, so it cannot simply borrow generic_alias_getattr.  __args__ is the
;; half that matters -- typing and every annotation reader ask for it by name,
;; and union_type carried neither a tp_getattr nor a tp_dict, so it answered
;; AttributeError while the tuple sat in ga_args.
;; ============================================================================
DEF_FUNC union_getattr, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    push rsi
    sub rsp, 8
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "__args__"
    call ap_strcmp
    test eax, eax
    jz .ug_args

    mov rax, [rsp + 8]
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "__parameters__"
    call ap_strcmp
    test eax, eax
    jz .ug_params

    mov rax, [rsp + 8]
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "__module__"
    call ap_strcmp
    test eax, eax
    jz .ug_module

    ; Everything else falls through to NULL so obj_getattr_raw / op_load_attr
    ; walks union_type's MRO (tp_dict methods + object_type) and binds cleanly.
    add rsp, 8
    pop rsi
    jmp .ug_missing

.ug_args:
    add rsp, 8
    pop rsi
    mov rax, [rbx + PyGenericAliasObject.ga_args]
    mov rdi, rax
    call obj_incref
    mov rax, [rbx + PyGenericAliasObject.ga_args]
    pop rbx
    leave
    ret

.ug_params:
    add rsp, 8
    pop rsi
    mov rdi, rbx
    extern generic_alias_parameters
    call generic_alias_parameters
    test rax, rax
    jz .ug_missing
    pop rbx
    leave
    ret

.ug_module:
    add rsp, 8
    pop rsi
    CSTRING rdi, "types"
    extern str_from_cstr_heap
    call str_from_cstr_heap
    pop rbx
    leave
    ret

.ug_missing:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
END_FUNC union_getattr

;; ============================================================================
;; union_operand_ok(rdi = a Value) -> eax = 1 when `|` may build a union of it
;;
;; CPython's is_unionable: a class, an existing union, a generic alias, or
;; None.  Two of the four were missing.  A class built by a metaclass of its
;; own is still a class, and asking whether its ob_type is one of the two
;; metatypes this tree ships answers no for it -- TYPE_FLAG_METATYPE is the
;; question that does not depend on which metatype made it.  And a generic
;; alias is what every modern annotation is written with: `list[int] | None`
;; is the shape, and `type Tree = int | list[Tree]` is the reason PEP 695's
;; lazy evaluation exists.
;; ============================================================================
DEF_FUNC union_operand_ok
    V_TEST_PTR rdi, rax
    ja .uok_no
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jnz .uok_yes
    lea rcx, [rel union_type]
    cmp rax, rcx
    je .uok_yes
    ; A generic alias or any subclass of one -- collections.abc's
    ; _CallableGenericAlias is that -- as CPython's PyObject_TypeCheck asks.
    mov rdx, rax
    lea rcx, [rel generic_alias_type]
.uok_ga:
    cmp rdx, rcx
    je .uok_yes
    mov rdx, [rdx + PyTypeObject.tp_base]
    test rdx, rdx
    jnz .uok_ga
    LOAD_NONE rcx
    cmp rdi, rcx
    je .uok_yes
    ; typing.TypeAliasType is unionable via PEP 604/695 (`Alias1 | Alias2`).
    mov rcx, [rel union_type_alias_cls]
    test rcx, rcx
    jz .uok_no
    cmp rax, rcx
    je .uok_yes
.uok_no:
    xor eax, eax
    leave
    ret
.uok_yes:
    mov eax, 1
    leave
    ret
END_FUNC union_operand_ok

section .bss
global union_type_alias_cls
union_type_alias_cls: resq 1
section .text

;; ============================================================================
;; union_repr(rdi = a UnionType) -> rax = "int | str", a str
;; ============================================================================
UR_BUF   equ 264
UR_SELF  equ 272
UR_FRAME equ 296            ; + 5 pushes = 336, 16-aligned
DEF_FUNC union_repr, UR_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov [rbp - UR_SELF], rdi
    lea rbx, [rbp - UR_BUF]
    xor r13d, r13d
    mov rdi, [rdi + PyGenericAliasObject.ga_args]
    test rdi, rdi
    jz .ur_done
    mov r14, [rdi + PyTupleObject.ob_size]
    mov r15, [rdi + PyTupleObject.ob_item]
    xor r12d, r12d
.ur_loop:
    cmp r12, r14
    jge .ur_done
    test r12, r12
    jz .ur_no_sep
    cmp r13, UR_BUF - 16
    jae .ur_done
    mov byte [rbx + r13], ' '
    mov byte [rbx + r13 + 1], '|'
    mov byte [rbx + r13 + 2], ' '
    add r13, 3
.ur_no_sep:
    mov rdi, [r15 + r12*8]
    mov rsi, rbx
    mov rdx, r13
    call ga_emit_name
    mov r13, rax
    inc r12
    jmp .ur_loop
.ur_done:
    mov rdi, rbx
    mov rsi, r13
    call str_new_heap
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC union_repr


;; ============================================================================
;; union_hash(rdi = PyGenericAliasObject*) -> rax = hash
;; union_richcompare(rdi = left, rsi = right, edx = op) -> Value
;;
;; Matches CPython's `hash(frozenset(args))` bit-for-bit using the exact same
;; fold as frozenset_hash (ga_args is already deduplicated), so
;; `hash(int | str) == hash(typing.Union[int, str]) == hash(frozenset((int, str)))`.
;; ============================================================================
UH_FRAME equ 16             ; + 2 pushes = 32
DEF_FUNC union_hash, UH_FRAME
    push rbx
    push r12
    mov rax, [rdi + PyGenericAliasObject.ga_args]
    test rax, rax
    jz .uh_empty
    mov r12, [rax + PyTupleObject.ob_size]
    mov rbx, [rax + PyTupleObject.ob_item]
    xor eax, eax
    test r12, r12
    jz .uh_done
    push rax
    xor ecx, ecx
.uh_loop:
    push rcx
    mov rdi, [rbx + rcx*8]
    extern obj_hash
    call obj_hash
    ERR_M1 .uh_raised
    ; Same per-element scramble as frozenset_hash:
    ; acc ^= ((h ^ 89869747) ^ (h << 16)) * 3644798167
    mov rsi, rax
    mov edi, 89869747
    xor rsi, rdi
    mov rdi, rax
    shl rdi, 16
    xor rsi, rdi
    mov rdi, 3644798167
    imul rsi, rdi
    pop rcx
    pop rdx
    xor rdx, rsi
    push rdx
    inc rcx
    cmp rcx, r12
    jb .uh_loop
    pop rax
.uh_done:
    mov rcx, r12
    inc rcx
    mov edi, 1927868237
    imul rcx, rdi
    xor rax, rcx
    mov rdx, rax
    mov rcx, rax
    shr rdx, 11
    shr rcx, 25
    xor rax, rdx
    xor rax, rcx
    mov edi, 69069
    imul rax, rdi
    mov edi, 907133923
    add rax, rdi
    cmp rax, -1
    jne .uh_ret
    mov eax, 590923713
.uh_ret:
    pop r12
    pop rbx
    leave
    ret
.uh_raised:
    add rsp, 16                 ; the index and the running hash
    mov rax, -1
    jmp .uh_ret
.uh_empty:
    xor r12d, r12d
    xor eax, eax
    jmp .uh_done
END_FUNC union_hash

;; ============================================================================
;; union_richcompare(rdi = left, rsi = right, edx = the operator,
;;                   rcx/r8 = their tags) -> (rax, edx) = True, False, or a
;;   NULL Value for an operator a union does not answer
;;
;; Two unions are equal when they hold the same members, whatever the order:
;; `int | str == str | int`.
;; ============================================================================
URC_LEFT  equ 8
URC_RIGHT equ 16
URC_OP    equ 24
URC_FRAME equ 32             ; + 2 pushes = 48
DEF_FUNC union_richcompare, URC_FRAME
    push rbx
    push r12
    cmp edx, PY_EQ
    je .ur_ok
    cmp edx, PY_NE
    jne .ur_decline
.ur_ok:
    mov [rbp - URC_OP], edx
    ; Both sides must be unions; anything else declines so the protocol can
    ; try the other operand.
    V_TEST_PTR rdi, rax
    ja .ur_decline
    V_TEST_PTR rsi, rax
    ja .ur_decline
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel union_type]
    cmp rax, rcx
    jne .ur_decline
    mov rax, [rsi + PyObject.ob_type]
    cmp rax, rcx
    jne .ur_decline
    mov [rbp - URC_LEFT], rdi
    mov [rbp - URC_RIGHT], rsi

    ; Set equality: every member of each side is present in the other.
    mov rdi, [rbp - URC_LEFT]
    mov rsi, [rbp - URC_RIGHT]
    call union_args_subset
    test eax, eax
    jz .ur_false
    mov rdi, [rbp - URC_RIGHT]
    mov rsi, [rbp - URC_LEFT]
    call union_args_subset
    test eax, eax
    jz .ur_false
.ur_true:
    cmp dword [rbp - URC_OP], PY_EQ
    je .ur_ret_true
    jmp .ur_ret_false
.ur_false:
    cmp dword [rbp - URC_OP], PY_EQ
    je .ur_ret_false
.ur_ret_true:
    RET_TRUE
    pop r12
    pop rbx
    leave
    ret
.ur_ret_false:
    RET_FALSE
    pop r12
    pop rbx
    leave
    ret
.ur_decline:
    xor eax, eax                    ; NULL Value = NotImplemented
    pop r12
    pop rbx
    leave
    ret
END_FUNC union_richcompare

;; ============================================================================
;; union_args_subset(rdi = a, rsi = b) -> eax = 1 when every member of a's
;; args tuple is also in b's.  Members are compared with
;; obj_richcompare_bool, not by pointer: union_operand_ok admits None and
;; nested unions as well as types.
;; ============================================================================
UAS_BITEMS equ 8
UAS_BSIZE  equ 16
UAS_AITEMS equ 24
UAS_ASIZE  equ 32
UAS_I      equ 40
UAS_J      equ 48           ; the inner index, across the compare
UAS_FRAME  equ 48           ; + 0 pushes = 48
DEF_FUNC_LOCAL union_args_subset, UAS_FRAME
    mov rax, [rdi + PyGenericAliasObject.ga_args]
    test rax, rax
    jz .uas_yes
    mov rcx, [rax + PyTupleObject.ob_size]
    mov [rbp - UAS_ASIZE], rcx
    mov rcx, [rax + PyTupleObject.ob_item]
    mov [rbp - UAS_AITEMS], rcx
    mov rax, [rsi + PyGenericAliasObject.ga_args]
    test rax, rax
    jz .uas_no
    mov rcx, [rax + PyTupleObject.ob_size]
    mov [rbp - UAS_BSIZE], rcx
    mov rcx, [rax + PyTupleObject.ob_item]
    mov [rbp - UAS_BITEMS], rcx
    mov qword [rbp - UAS_I], 0
.uas_outer:
    mov rax, [rbp - UAS_I]
    cmp rax, [rbp - UAS_ASIZE]
    jae .uas_yes
    xor ecx, ecx
.uas_inner:
    cmp rcx, [rbp - UAS_BSIZE]
    jae .uas_no
    mov [rbp - UAS_J], rcx
    mov rax, [rbp - UAS_AITEMS]
    mov r8, [rbp - UAS_I]
    mov rdi, [rax + r8*8]
    mov rax, [rbp - UAS_BITEMS]
    mov rsi, [rax + rcx*8]
    mov edx, PY_EQ
    extern obj_richcompare_bool
    call obj_richcompare_bool   ; err: -1 handled by caller
    mov rcx, [rbp - UAS_J]
    ; -1 is "the comparison raised".  There is no way to report that through
    ; tp_richcompare here -- a NULL Value means NotImplemented, not failure --
    ; but the scan must at least stop, or the next comparison runs more Python
    ; over the top of the pending exception.
    test eax, eax
    jl .uas_no
    cmp eax, 1
    je .uas_found
    inc rcx
    jmp .uas_inner
.uas_found:
    inc qword [rbp - UAS_I]
    jmp .uas_outer
.uas_yes:
    mov eax, 1
    leave
    ret
.uas_no:
    xor eax, eax
    leave
    ret
END_FUNC union_args_subset

;; ============================================================================
;; union_subscript(rdi = UnionType, rsi = key Value) -> Value or 0
;; Substitutes type parameters in a union (e.g. `(list[T] | int)[str]`) and
;; re-unions the resulting members via `|` (flattening & deduplicating).
;; Fails: 0
;; ============================================================================
USUB_SELF  equ 8
USUB_KEY   equ 16
USUB_GA    equ 24
USUB_SUB   equ 32
USUB_ACC   equ 40
USUB_IDX   equ 48
USUB_FRAME equ 48                       ; + 0 pushes = 48, 16-aligned
global union_subscript
DEF_FUNC union_subscript, USUB_FRAME
    mov [rbp - USUB_SELF], rdi
    mov [rbp - USUB_KEY], rsi

    ; Build temporary GenericAlias(union_type, self.ga_args) and run
    ; generic_alias_subscript on it.
    lea rdi, [rel union_type]
    mov rcx, [rbp - USUB_SELF]
    mov rsi, [rcx + PyGenericAliasObject.ga_args]
    call generic_alias_new
    test rax, rax
    jz .fail
    mov [rbp - USUB_GA], rax

    mov rdi, rax
    mov rsi, [rbp - USUB_KEY]
    extern generic_alias_subscript
    call generic_alias_subscript
    push rax
    sub rsp, 8
    mov rdi, [rbp - USUB_GA]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .fail
    mov [rbp - USUB_SUB], rax

    ; Fold `|` over the substituted args tuple
    mov r8, [rax + PyGenericAliasObject.ga_args]
    mov rcx, [r8 + PyTupleObject.ob_size]
    test rcx, rcx
    jz .fail_sub
    mov r9, [r8 + PyTupleObject.ob_item]
    mov rax, [r9]
    INCREF_V rax, rdx
    mov [rbp - USUB_ACC], rax
    mov qword [rbp - USUB_IDX], 1
.fold:
    mov rdx, [rbp - USUB_SUB]
    mov r8, [rdx + PyGenericAliasObject.ga_args]
    mov rcx, [rbp - USUB_IDX]
    cmp rcx, [r8 + PyTupleObject.ob_size]
    jge .done
    mov r9, [r8 + PyTupleObject.ob_item]
    mov rdi, [rbp - USUB_ACC]
    mov rsi, [r9 + rcx*8]
    extern obj_binary_op
    mov edx, NB_OR
    call obj_binary_op                  ; err: checked via test rax, rax
    push rax
    sub rsp, 8
    mov rax, [rbp - USUB_ACC]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .fail_sub
    mov [rbp - USUB_ACC], rax
    inc qword [rbp - USUB_IDX]
    jmp .fold
.done:
    mov rdi, [rbp - USUB_SUB]
    call obj_decref
    mov rax, [rbp - USUB_ACC]
    leave
    ret
.fail_sub:
    mov rdi, [rbp - USUB_SUB]
    call obj_decref
.fail:
    RET_NULL
    leave
    ret
END_FUNC union_subscript

;; union_method_getitem(rdi = args, rsi = nargs) -> Value or 0
global union_method_getitem
DEF_FUNC union_method_getitem
    NO_KEYWORDS_RET "__getitem__() takes no keyword arguments", .fail
    cmp rsi, 2
    jne .bad
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call union_subscript                ; err: returned directly
    leave
    ret
.bad:
    extern exc_TypeError_type
    FAIL exc_TypeError_type, "__getitem__() takes exactly one argument", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC union_method_getitem

;; union_method_instancecheck(rdi = args, rsi = nargs) -> bool Value or 0
global union_method_instancecheck
DEF_FUNC union_method_instancecheck
    NO_KEYWORDS_RET "__instancecheck__() takes no keyword arguments", .fail
    cmp rsi, 2
    jne .bad
    sub rsp, 16
    mov rax, [rdi + ARG1]                  ; obj
    mov rcx, [rdi]                      ; self (union)
    mov [rsp], rax
    mov [rsp + 8], rcx
    mov rdi, rsp
    mov esi, 2
    extern builtin_isinstance
    call builtin_isinstance             ; err: returned directly
    add rsp, 16
    leave
    ret
.bad:
    FAIL exc_TypeError_type, "__instancecheck__() takes exactly one argument", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC union_method_instancecheck

;; union_method_subclasscheck(rdi = args, rsi = nargs) -> bool Value or 0
global union_method_subclasscheck
DEF_FUNC union_method_subclasscheck
    NO_KEYWORDS_RET "__subclasscheck__() takes no keyword arguments", .fail
    cmp rsi, 2
    jne .bad
    sub rsp, 16
    mov rax, [rdi + ARG1]                  ; cls
    mov rcx, [rdi]                      ; self (union)
    mov [rsp], rax
    mov [rsp + 8], rcx
    mov rdi, rsp
    mov esi, 2
    extern builtin_issubclass
    call builtin_issubclass             ; err: returned directly
    add rsp, 16
    leave
    ret
.bad:
    FAIL exc_TypeError_type, "__subclasscheck__() takes exactly one argument", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC union_method_subclasscheck
