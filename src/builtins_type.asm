; builtins_type.asm - isinstance() and issubclass(), and the question they
; both have to ask first.
;
; Implements isinstance(), issubclass(), and their shared obj_declared_class
; helper (which checks an object's __class__ attribute before falling back to
; its concrete type).
;
; The invariant that matters here: obj_declared_class hands back either 0 or an
; OWNED reference, and every exit that can be reached after it has run must
; release it exactly once.  A slot that is released on a path that never wrote
; it decrements a word at whatever address the machine stack was holding.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"

; --- objects and refcounting ---
extern obj_decref
extern obj_dealloc
extern obj_getattr_opt
extern dunder_name_obj

; --- types this asks about by identity ---
extern bool_type
extern float_type
extern int_type
extern none_type
extern tuple_type
extern union_type
extern generic_alias_type

; --- the type machinery ---
extern type_check_is_class
extern type_custom_check
extern type_is_subtype

; --- singletons and the exception plumbing ---
extern bool_true
extern bool_false
extern exc_RecursionError_type
extern exc_TypeError_type
extern obj_richcompare_bool
extern recursion_limit
extern set_exception

section .text


;; ============================================================================
;; builtin_isinstance(PyObject **args, int64_t nargs) -> rax = Value
;; isinstance(obj, type) -> True/False
;; Walks the full tp_base chain for inheritance.
;; ============================================================================
ISI_OBJ   equ 8         ; the object as a Value, for __instancecheck__
ISI_DECL  equ 16        ; obj.__class__, when it is a class and differs
ISI_FRAME equ 16            ; + 2 pushes = 32

;; ============================================================================
;; obj_declared_class(rdi = the object as a Value) -> rax = its __class__ when
;;   that is a class and is NOT simply type(obj), else 0.  A NEW reference.
;;
;; CPython asks an object what class it says it belongs to, not only what
;; class it is: an object with a __class__ of its own -- a mock, mostly -- is
;; judged by the answer.  isinstance() consults both, and so does
;; _abc_instancecheck.
;;
;; Returns 0 for anything that is not a heap object, has no __class__, or
;; whose __class__ is the type it already has.
;; Fails: 0?
;; A __class__ lookup that raises propagates out of isinstance().
;; obj_getattr_opt suppresses only the AttributeError meaning "absent", so 0
;; with no pending exception always means "nothing declared".
;; ============================================================================
extern obj_getattr_opt
extern dunder_name_obj
ODC_OBJ   equ 8
ODC_TYPE  equ 16
ODC_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC obj_declared_class, ODC_FRAME
    mov [rbp - ODC_OBJ], rdi
    V_TEST_PTR rdi, rax
    ja .odc_none
    test rdi, rdi
    jz .odc_none

    mov rax, [rdi + PyObject.ob_type]
    mov [rbp - ODC_TYPE], rax   ; the real type

    lea rdi, [rel isi_class_attr]
    call dunder_name_obj        ; borrowed, interned by literal
    mov rsi, rax
    mov rdi, [rbp - ODC_OBJ]
    call obj_getattr_opt
    test rax, rax
    jz .odc_none                ; absent -- or it raised, and that is pending

    ; __class__ is whatever the property returned, and that need not be an
    ; object at all.  `class B: __class__ = property(lambda s: 42)` handed an
    ; int IMMEDIATE to type_check_is_class and then to obj_decref, which
    ; decremented a word at V_INT_BIAS + 42.  A non-pointer is not a class, and
    ; DECREF_V is the release that knows there is nothing to release.
    V_TEST_PTR rax, rcx
    ja .odc_drop_value

    push rax
    mov rdi, rax
    call type_check_is_class
    pop rdi
    test eax, eax
    jz .odc_drop
    cmp rdi, [rbp - ODC_TYPE]
    je .odc_drop                ; the same answer, so it adds nothing
    mov rax, rdi
    leave
    ret
.odc_drop:
    call obj_decref
.odc_none:
    xor eax, eax
    leave
    ret
.odc_drop_value:
    mov rdi, rax
    DECREF_V rdi, rcx
    xor eax, eax
    leave
    ret
END_FUNC obj_declared_class

;; ============================================================================
;; builtin_isinstance(rdi = args, rsi = nargs) -> rax = Value, True or False
;; Fails: 0
;;
;; The frame constants are above, beside the header that describes what this
;; answers; only obj_declared_class stands between the two, because this needs
;; it before it can start.
;;
;; ISI_DECL holds an OWNED reference and .isi_release_declared releases it, so
;; it is zeroed in the prologue: the arm that leaves for .isinstance_false on
;; an unknown tag never reaches the store, and released the stack instead.
;; ============================================================================
DEF_FUNC builtin_isinstance, ISI_FRAME
    push rbx
    push r12

    ; Before anything can jump to .isinstance_false, which releases it.
    ; obj_declared_class() writes this slot much further down, but the
    ; "unknown non-pointer tag" arm below leaves for .isinstance_false without
    ; ever reaching that store -- and .isi_release_declared then obj_decref'd
    ; whatever the stack happened to hold.  It was a live code object's
    ; bytecode: one decrement turned a RETURN_VALUE (83) into an 82, and the
    ; eval loop died on an opcode CPython 3.12 does not assign.
    ;
    ; abc_instancecheck_func has always zeroed its equivalent slot here.
    mov qword [rbp - ISI_DECL], 0

    cmp rsi, 2
    jne .isinstance_error

    extern bool_true
    extern bool_false

    mov rax, [rdi]
    mov [rbp - ISI_OBJ], rax   ; the object as a Value, for __instancecheck__
    mov rax, [rdi]             ; rax = args[0] = obj
    V_UNPACK rax, r8
    mov rcx, [rdi + 8]         ; rcx = args[1] = type_to_check
    V_UNPACK rcx, r9

    ; Get obj's type (tag-aware for all inline types)
    cmp r8d, TAG_SMALLINT
    je .isinstance_smallint
    cmp r8d, TAG_FLOAT
    je .isinstance_float
    cmp r8d, TAG_PTR
    jne .isinstance_false      ; unknown non-pointer tag → False
    mov rdx, [rax + PyObject.ob_type]
    jmp .isinstance_got_type

.isinstance_none:
    lea rdx, [rel none_type]
    jmp .isinstance_got_type

.isinstance_smallint:
    lea rdx, [rel int_type]
    jmp .isinstance_got_type

.isinstance_float:
    lea rdx, [rel float_type]
    jmp .isinstance_got_type

.isinstance_bool:
    lea rdx, [rel bool_type]

.isinstance_got_type:
    ; rdx = obj's type, rcx = type_to_check (may be tuple)
    ; Second arg must be TAG_PTR (type or tuple)
    cmp r9d, TAG_PTR
    jne .isinstance_type_error
    mov rax, [rcx + PyObject.ob_type]
    extern tuple_type
    lea r8, [rel tuple_type]
    cmp rax, r8
    je .isinstance_tuple
    ; A parameterized generic has its own refusal in CPython, and saying only
    ; that it is not a type buries which of the two mistakes it was.
    extern generic_alias_type
    lea r8, [rel generic_alias_type]
    cmp rax, r8
    je .isinstance_generic
    ; A union is its members, and isinstance over one is isinstance over
    ; them: CPython treats `int | str` exactly as it treats `(int, str)`.
    ; The message here has always said "or a union"; nothing accepted one.
    extern union_type
    lea r8, [rel union_type]
    cmp rax, r8
    jne .isinstance_not_union
    mov rcx, [rcx + PyGenericAliasObject.ga_args]
    jmp .isinstance_tuple
.isinstance_not_union:
    ; First check if arg2 is a real class (type or user metaclass instance).
    push rcx
    push rdx
    mov rdi, rcx
    extern type_check_is_class
    call type_check_is_class
    pop rdx
    pop rcx
    test eax, eax
    jz .isinstance_nonclass

    ; A metaclass may define __instancecheck__ -- that is how ABCMeta makes
    ; isinstance() consult a registry rather than the MRO.
    push rcx
    push rdx
    mov rdi, rcx                ; the class
    mov rsi, [rbp - ISI_OBJ]    ; the object
    CSTRING rdx, "__instancecheck__"
    extern type_custom_check
    call type_custom_check
    ERR_M1 .isinstance_fail     ; the hook raised, or its answer's __bool__ did
    pop rdx
    pop rcx
    cmp eax, -1
    je .isinstance_check
    test eax, eax
    jz .isinstance_false
    jmp .isinstance_true

.isinstance_nonclass:
    ; Non-class arg2 (e.g. typing.Union[int, str], typing._GenericAlias, or a
    ; duck-typed AbstractSuper with __bases__):
    ; 1. Check type(arg2).__instancecheck__(arg2, obj) first!
    push rcx
    push rdx
    mov rdi, rcx
    mov rsi, [rbp - ISI_OBJ]
    CSTRING rdx, "__instancecheck__"
    call type_custom_check
    ERR_M1 .isinstance_fail
    pop rdx
    pop rcx
    cmp eax, -1
    je .isinstance_abstract
    test eax, eax
    jz .isinstance_false
    jmp .isinstance_true

.isinstance_abstract:
    ; 2. Duck-typed abstract class fallback: arg2 must have a tuple __bases__.
    push rcx
    push rdx
    mov rdi, rcx
    call abstract_get_bases
    pop rdx
    pop rcx
    ERR_PENDING .isinstance_fail
    test rax, rax
    jz .isinstance_type_error
    push rcx
    push rdx
    mov rdi, rax
    call obj_decref
    pop rdx
    pop rcx

    ; Read obj.__class__ (any value, not restricted to real classes)
    push rcx
    push rdx
    lea rdi, [rel isi_class_attr]
    call dunder_name_obj
    mov rsi, rax
    mov rdi, [rbp - ISI_OBJ]
    call obj_getattr_opt
    test rax, rax
    jnz .isi_abs_have_cls
    call swallow_attr_error
.isi_abs_have_cls:
    pop rdx
    pop rcx
    ERR_PENDING .isinstance_fail
    test rax, rax
    jz .isinstance_false
    mov [rbp - ISI_DECL], rax   ; released on every exit via .isi_release_declared
    mov rdi, rax
    mov rsi, rcx
    call abstract_issubclass
    ERR_M1 .isinstance_fail
    test eax, eax
    jnz .isinstance_true
    jmp .isinstance_false

.isinstance_check:
    ; The MRO, not the tp_base chain: a class with several bases is an
    ; instance of all of them.
    extern type_is_subtype
    push rcx                    ; the target class: type_is_subtype clobbers it
    push rcx
    mov rdi, rdx
    mov rsi, rcx
    call type_is_subtype
    pop rcx
    pop rcx
    test eax, eax
    jnz .isinstance_true

    ; ...and only then check what the object declares via __class__.  Matching
    ; CPython's object_isinstance order (PyObject_TypeCheck first) ensures
    ; `isinstance(x, type(x))` never triggers a __class__ property.
    push rcx                    ; the target class: the call clobbers it
    push rcx
    mov rdi, [rbp - ISI_OBJ]
    call obj_declared_class
    ERR_PENDING .isinstance_fail
    pop rcx
    pop rcx
    mov [rbp - ISI_DECL], rax
    test rax, rax
    jz .isinstance_false
    mov rdi, rax
    mov rsi, rcx
    call type_is_subtype
    test eax, eax
    jnz .isinstance_true
    jmp .isinstance_false

.isinstance_tuple:
    ; Recursion guard for deeply nested tuples (test_isinstance_recursion_limit)
    mov rax, [gs:ThreadState.c_recursion_depth]
    cmp rax, 1500
    jge .isinstance_rec_err
    inc qword [gs:ThreadState.c_recursion_depth]
    ; rcx = tuple of types. Check obj against each.
    mov rbx, rcx               ; rbx = tuple
    mov r12, rdx               ; r12 = obj's type (saved)
    mov rsi, [rbx + PyTupleObject.ob_item]  ; payloads
    mov rcx, [rbx + PyTupleObject.ob_size]
    xor r8d, r8d               ; index
.isinstance_tuple_loop:
    cmp r8, rcx
    jge .isinstance_tuple_false
    push rcx
    push r8
    push rsi
    push rsi                   ; keep the stack 16-byte aligned
    ; Recurse over each tuple element (matching CPython) so nested tuples,
    ; unions, parameterized generics, and invalid non-class elements all follow
    ; the same top-level validation and dispatch.
    mov rdi, [rsi + r8*8]      ; the element, a Value
    sub rsp, 16
    mov rax, [rbp - ISI_OBJ]
    mov [rsp], rax
    mov [rsp + 8], rdi
    mov rdi, rsp
    mov esi, 2
    call builtin_isinstance             ; err: checked via test rax, rax below
    test rax, rax
    jz .isinstance_tuple_fail
    add rsp, 16
    V_UNPACK rax, rdx
    lea rcx, [rel bool_true]
    cmp rax, rcx
    pop rsi
    pop rsi
    pop r8
    pop rcx
    je .isinstance_tuple_true
    inc r8
    jmp .isinstance_tuple_loop
.isinstance_tuple_true:
    dec qword [gs:ThreadState.c_recursion_depth]
    jmp .isinstance_true
.isinstance_tuple_false:
    dec qword [gs:ThreadState.c_recursion_depth]
    jmp .isinstance_false
.isinstance_tuple_fail:
    dec qword [gs:ThreadState.c_recursion_depth]
    jmp .isinstance_fail
.isinstance_rec_err:
    FAIL exc_RecursionError_type, "maximum recursion depth exceeded in __instancecheck__", .isinstance_fail

.isinstance_false:
    call .isi_release_declared
    lea rax, [rel bool_false]
    INCREF rax
    pop r12
    pop rbx
    mov edx, TAG_PTR
    leave
    V_PACK rax, rdx             ; builtins return one Value
    ret

.isinstance_true:
    call .isi_release_declared
    lea rax, [rel bool_true]
    INCREF rax
    pop r12
    pop rbx
    mov edx, TAG_PTR
    leave
    V_PACK rax, rdx             ; builtins return one Value
    ret

.isi_release_declared:
    mov rax, [rbp - ISI_DECL]
    test rax, rax
    jz .isi_nothing
    mov qword [rbp - ISI_DECL], 0
    DECREF_V rax, rcx
.isi_nothing:
    ret

.isinstance_generic:
    FAIL exc_TypeError_type, \
          "isinstance() argument 2 cannot be a parameterized generic", .isinstance_fail

.isinstance_type_error:
    FAIL exc_TypeError_type, "isinstance() arg 2 must be a type, a tuple of types, or a union", .isinstance_fail

.isinstance_error:
    CSTRING rdi, "isinstance expected 2 arguments, got "
    xor edx, edx
    extern set_type_error_counted
    call set_type_error_counted
    ; fall through
.isinstance_fail:
    ; Reached from inside the tuple loop and the declared-class call, with
    ; their pushes still on the stack: rsp goes back to the two saved
    ; registers before anything is popped.
    lea rsp, [rbp - ISI_FRAME - 16]
    call .isi_release_declared
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC builtin_isinstance

;; ============================================================================
;; builtin_issubclass(PyObject **args, int64_t nargs) -> rax = Value
;; Fails: 0
;; issubclass(cls, parent) -> True/False
;; Walks the full tp_base chain for inheritance.
;; Supports tuple second arg: issubclass(cls, (type1, type2, ...))
;; ============================================================================
ISC_CLS   equ 8         ; args[0] as a Value, for the recursion over a tuple
ISC_FRAME equ 24            ; + 3 pushes = 48, 16-aligned
DEF_FUNC builtin_issubclass, ISC_FRAME
    push rbx
    push r12
    push r13

    cmp rsi, 2
    jne .issubclass_error

    mov rdx, [rdi]             ; rdx = args[0] = cls
    mov [rbp - ISC_CLS], rdx   ; the Value, which the payload below is not
    V_UNPACK rdx, r8
    mov rcx, [rdi + 8]         ; rcx = args[1] = parent
    V_UNPACK rcx, r9

    ; The SECOND argument decides first:
    ;   - tuple -> recurse over elements
    ;   - types.UnionType -> recurse over ga_args
    ;   - types.GenericAlias -> TypeError
    ;   - type(arg2).__subclasscheck__ -> custom hook (handles ABCMeta,
    ;     typing.Union, typing._GenericAlias, etc.)
    cmp r9d, TAG_PTR
    jne .issubclass_check_arg1
    mov rax, [rcx + PyObject.ob_type]
    lea r10, [rel tuple_type]
    cmp rax, r10
    je .issubclass_tuple
    lea r10, [rel union_type]
    cmp rax, r10
    jne .issubclass_not_union
    mov rcx, [rcx + PyGenericAliasObject.ga_args]
    jmp .issubclass_tuple
.issubclass_not_union:
    lea r10, [rel generic_alias_type]
    cmp rax, r10
    je .issubclass_generic

    ; Custom __subclasscheck__ on type(arg2) before checking arg1/arg2 are types
    push rcx
    push rdx
    push r8
    push r9
    mov rdi, rcx
    mov rsi, [rbp - ISC_CLS]
    CSTRING rdx, "__subclasscheck__"
    call type_custom_check
    ERR_M1 .issubclass_fail
    pop r9
    pop r8
    pop rdx
    pop rcx
    cmp eax, -1
    jne .issubclass_from_hook

.issubclass_check_arg1:
    ; Check if arg1 is a real class
    cmp r8d, TAG_PTR
    jne .issubclass_arg1_error
    push rcx
    push rdx
    push r9
    sub rsp, 8
    mov rdi, rdx
    call type_check_is_class
    add rsp, 8
    pop r9
    pop rdx
    pop rcx
    test eax, eax
    jz .issubclass_abstract_check

    ; arg1 is a real class; check if arg2 is a real class
    cmp r9d, TAG_PTR
    jne .issubclass_arg2_error
    push rcx
    push rdx
    mov rdi, rcx
    call type_check_is_class
    pop rdx
    pop rcx
    test eax, eax
    jz .issubclass_abstract_arg2

    ; Fast path: both arg1 and arg2 are real classes
    mov rdi, rdx
    mov rsi, rcx
    call type_is_subtype
    test eax, eax
    jnz .issubclass_true
    jmp .issubclass_false

.issubclass_abstract_check:
    ; arg1 is not a real class: must have tuple __bases__ (duck-typed class)
    push rcx
    push rdx
    push r9
    sub rsp, 8
    mov rdi, [rbp - ISC_CLS]
    call abstract_get_bases             ; err: checked via ERR_PENDING after pop
    add rsp, 8
    pop r9
    pop rdx
    pop rcx
    ERR_PENDING .issubclass_fail
    test rax, rax
    jz .issubclass_arg1_error
    push rcx
    push rdx
    push r9
    sub rsp, 8
    mov rdi, rax
    call obj_decref
    add rsp, 8
    pop r9
    pop rdx
    pop rcx
    cmp r9d, TAG_PTR
    jne .issubclass_arg2_error

.issubclass_abstract_arg2:
    ; Verify arg2 is a real class OR has tuple __bases__
    push rcx
    push rdx
    mov rdi, rcx
    call type_check_is_class
    pop rdx
    pop rcx
    test eax, eax
    jnz .issubclass_do_abstract
    push rcx
    push rdx
    mov rdi, rcx
    call abstract_get_bases
    pop rdx
    pop rcx
    ERR_PENDING .issubclass_fail
    test rax, rax
    jz .issubclass_arg2_error
    push rcx
    push rdx
    mov rdi, rax
    call obj_decref
    pop rdx
    pop rcx

.issubclass_do_abstract:
    mov rdi, [rbp - ISC_CLS]
    mov rsi, rcx
    call abstract_issubclass
    ERR_M1 .issubclass_fail
    test eax, eax
    jnz .issubclass_true
    jmp .issubclass_false

.issubclass_from_hook:
    test eax, eax
    jnz .issubclass_true
    jmp .issubclass_false

.issubclass_tuple:
    mov rax, [gs:ThreadState.c_recursion_depth]
    cmp rax, 1500
    jge .issubclass_rec_err
    inc qword [gs:ThreadState.c_recursion_depth]
    ; rcx = tuple of types. Check cls against each.
    mov rbx, rcx               ; rbx = tuple
    mov r12, rdx               ; r12 = cls (saved)
    mov rsi, [rbx + PyTupleObject.ob_item]  ; payloads array
    mov r13, [rbx + PyTupleObject.ob_size]  ; count
    xor r8d, r8d               ; index
.issubclass_tuple_loop:
    cmp r8, r13
    jge .issubclass_tuple_false
    push rsi
    push r8
    ; Recurse over each tuple element so nested tuples and non-class elements
    ; receive the same validation as top-level calls.
    mov rdi, [rsi + r8*8]      ; the element, a Value
    sub rsp, 16
    mov rax, [rbp - ISC_CLS]
    mov [rsp], rax             ; cls, as the Value it arrived as
    mov [rsp + 8], rdi
    mov rdi, rsp
    mov esi, 2
    call builtin_issubclass             ; err: checked via test rax, rax below
    test rax, rax
    jz .issubclass_tuple_fail
    add rsp, 16
    V_UNPACK rax, rdx
    lea rcx, [rel bool_true]
    cmp rax, rcx
    pop r8
    pop rsi
    je .issubclass_tuple_true
    inc r8
    jmp .issubclass_tuple_loop
.issubclass_tuple_true:
    dec qword [gs:ThreadState.c_recursion_depth]
    jmp .issubclass_true
.issubclass_tuple_false:
    dec qword [gs:ThreadState.c_recursion_depth]
    jmp .issubclass_false
.issubclass_tuple_fail:
    dec qword [gs:ThreadState.c_recursion_depth]
    jmp .issubclass_fail
.issubclass_rec_err:
    FAIL exc_RecursionError_type, "maximum recursion depth exceeded in __subclasscheck__", .issubclass_fail

.issubclass_false:
    lea rax, [rel bool_false]
    INCREF rax
    pop r13
    pop r12
    pop rbx
    mov edx, TAG_PTR
    leave
    V_PACK rax, rdx             ; builtins return one Value
    ret

.issubclass_true:
    lea rax, [rel bool_true]
    INCREF rax
    pop r13
    pop r12
    pop rbx
    mov edx, TAG_PTR
    leave
    V_PACK rax, rdx             ; builtins return one Value
    ret

.issubclass_arg1_error:
    FAIL exc_TypeError_type, "issubclass() arg 1 must be a class", .issubclass_fail

.issubclass_arg2_error:
    FAIL exc_TypeError_type, "issubclass() arg 2 must be a class, a tuple of classes, or a union", .issubclass_fail
.issubclass_generic:
    FAIL exc_TypeError_type, \
          "issubclass() argument 2 cannot be a parameterized generic", .issubclass_fail

.issubclass_error:
    CSTRING rdi, "issubclass expected 2 arguments, got "
    xor edx, edx
    call set_type_error_counted
    ; fall through
.issubclass_fail:
    ; As isinstance's: the tuple loop arrives with its pushes outstanding.
    lea rsp, [rbp - ISC_FRAME - 24]
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC builtin_issubclass


section .rodata
isi_class_attr:  db "__class__", 0
isi_bases_attr:  db "__bases__", 0

section .text

;; ============================================================================
;; swallow_attr_error() -> void
;; Clears pending AttributeError (or subclass), matching CPython's
;; _PyObject_LookupAttr / abstract_get_bases masking semantics.
;; Preserves rax = 0.
;; ============================================================================
DEF_FUNC_LOCAL swallow_attr_error, 0
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .done
    mov rdi, [rax + PyObject.ob_type]
    extern exc_AttributeError_type
    lea rsi, [rel exc_AttributeError_type]
    call type_is_subtype
    test eax, eax
    jz .done
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    mov qword [gs:ThreadState.attr_error_pending], 0
    call obj_decref
.done:
    xor eax, eax
    leave
    ret
END_FUNC swallow_attr_error

;; ============================================================================
;; abstract_get_bases(rdi = obj Value) -> rax = owned tuple of __bases__, or 0
;; Fails: 0? (0 with no pending exc means absent or not a tuple)
;; ============================================================================
AGB_OBJ   equ 8
AGB_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL abstract_get_bases, AGB_FRAME
    mov [rbp - AGB_OBJ], rdi
    V_TEST_PTR rdi, rax
    ja .none
    test rdi, rdi
    jz .none
    lea rdi, [rel isi_bases_attr]
    call dunder_name_obj
    mov rsi, rax
    mov rdi, [rbp - AGB_OBJ]
    call obj_getattr_opt                ; err: AttributeError masked; others via ERR_PENDING
    test rax, rax
    jnz .have_val
    call swallow_attr_error
    jmp .none
.have_val:
    V_TEST_PTR rax, rcx
    ja .drop_val
    lea rcx, [rel tuple_type]
    cmp [rax + PyObject.ob_type], rcx
    je .ok
    mov rdi, rax
    call obj_decref
.none:
    xor eax, eax
    leave
    ret
.drop_val:
    DECREF_V rax, rcx
    xor eax, eax
    leave
    ret
.ok:
    leave
    ret
END_FUNC abstract_get_bases

;; ============================================================================
;; abstract_issubclass(rdi = derived Value, rsi = cls Value) -> rax = 1, 0, or -1
;; Recursive duck-typed __bases__ walk with C recursion guard.
;; Fails: -1
;; ============================================================================
AIS_DER   equ 8
AIS_CLS   equ 16
AIS_BASES equ 24
AIS_IDX   equ 32
AIS_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL abstract_issubclass, AIS_FRAME
    mov [rbp - AIS_DER], rdi
    mov [rbp - AIS_CLS], rsi

    mov rax, [gs:ThreadState.c_recursion_depth]
    cmp rax, 1500
    jge .rec_err
    inc qword [gs:ThreadState.c_recursion_depth]

    ; Fast identity check + richcompare equality (derived == cls)
    cmp rdi, rsi
    je .ret_true
    mov edx, PY_EQ
    call obj_richcompare_bool           ; err: checked via test eax, eax / js
    test eax, eax
    js .ret_err
    jnz .ret_true

    ; Walk derived.__bases__
    mov rdi, [rbp - AIS_DER]
    call abstract_get_bases
    ERR_PENDING .ret_err
    test rax, rax
    jz .ret_false
    mov [rbp - AIS_BASES], rax
    mov qword [rbp - AIS_IDX], 0
.loop:
    mov rax, [rbp - AIS_BASES]
    mov rcx, [rbp - AIS_IDX]
    cmp rcx, [rax + PyTupleObject.ob_size]
    jge .loop_false
    mov r8, [rax + PyTupleObject.ob_item]
    mov rdi, [r8 + rcx*8]
    mov rsi, [rbp - AIS_CLS]
    call abstract_issubclass
    ERR_M1 .loop_err
    test eax, eax
    jnz .loop_true
    inc qword [rbp - AIS_IDX]
    jmp .loop
.loop_true:
    mov rdi, [rbp - AIS_BASES]
    call obj_decref
.ret_true:
    dec qword [gs:ThreadState.c_recursion_depth]
    mov eax, 1
    leave
    ret
.loop_false:
    mov rdi, [rbp - AIS_BASES]
    call obj_decref
.ret_false:
    dec qword [gs:ThreadState.c_recursion_depth]
    xor eax, eax
    leave
    ret
.loop_err:
    mov rdi, [rbp - AIS_BASES]
    call obj_decref
.ret_err:
    dec qword [gs:ThreadState.c_recursion_depth]
    mov rax, -1
    leave
    ret
.rec_err:
    FAIL exc_RecursionError_type, "maximum recursion depth exceeded in __subclasscheck__", .rec_fail
.rec_fail:
    mov rax, -1
    leave
    ret
END_FUNC abstract_issubclass
