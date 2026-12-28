; builtins_func.asm - what a builtin FUNCTION is, beyond being called.
;
; Implements PyBuiltinObject's machinery beyond invocation: its attributes
; (__name__, __qualname__, __module__, __self__, __get__), repr, dealloc, the
; stamp distinguishing a type's method from a module's function, and
; builtin_kind_of.
;
; They belong together because they all read the same three fields --
; func_name, func_owner and func_kind -- and because func_kind is what answers
; "is this a descriptor", which is the question every attribute-lookup site
; asks through builtin_should_bind.

%include "macros.inc"
%include "object.inc"
%include "builtindoc.inc"
%include "clinic.inc"
%include "opcodes.inc"

extern type_short_name
extern str_data_cmp
extern bfg_get_cached
extern bfr_close
extern bfr_function_open
extern bfr_method_open
extern bfr_objects
extern bfr_of
extern bfr_of_type_object
extern bfr_on_type_open
extern bfr_wrapper_open
extern bko_contains_methods
extern bko_contains_name
extern bko_getitem_methods
extern bko_getitem_name
extern bko_name_in_table
extern bko_name_is
extern bko_type_in_table
extern dict_add_none
extern hash_not_implemented
extern mn___hash__
extern bko_wrapper_names
extern builtin_func_new
extern builtin_func_repr_unknown_str
extern builtin_func_type
extern method_descriptor_type
extern wrapper_descriptor_type
extern exc_TypeError_type
extern exc_format
extern obj_decref
extern set_exception
extern str_from_cstr
extern str_from_cstr_heap

extern builtin_doc_lookup

section .text

;; ============================================================================
;; builtin_func_getattr(rdi = the builtin, rsi = a name str) -> rax = a Value,
;; or 0 when there is no such attribute
;;
;; __name__, __qualname__ and __module__.  The stdlib asks for the first two
;; by name -- statistics decorates with functools and reads f.__name__, and
;; anything that builds a wrapper does the same -- and a builtin had no
;; tp_getattr at all, so the lookup fell through to a type-dict search that
;; answered nothing.
;;
;; __qualname__ is "str.upper" for a method and just the name for a plain
;; function, which is the distinction func_owner already records.  __module__
;; is "builtins" for a plain builtin and None for a method, as CPython's is.
;; ============================================================================
BFG_SELF  equ 8
BFG_NAME  equ 16
BFG_BUF   equ 208
BFG_FRAME equ 208           ; + 1 push = 216... one word more to land right
global builtin_func_getattr
DEF_FUNC builtin_func_getattr, 216      ; + 1 push = 224, 16-aligned
    push rbx
    mov rbx, rdi
    mov [rbp - BFG_SELF], rdi
    mov [rbp - BFG_NAME], rsi

    ; __get__ is answered here rather than from the type's dict, because it is
    ; a per-OBJECT question: CPython's method_descriptor and wrapper_descriptor
    ; have one and its builtin_function_or_method does not, and this tree has
    ; a single type for all three.  The stdlib asks hasattr(f, '__get__') to
    ; decide whether something is a descriptor -- inspect, enum and dataclasses
    ; all do -- so a shared tp_dict entry answered True for `len`.
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "__get__"
    call str_data_cmp
    test eax, eax
    jz .bfg_get

    mov rdi, [rbp - BFG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "__name__"
    call str_data_cmp
    test eax, eax
    jz .bfg_name

    mov rdi, [rbp - BFG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "__qualname__"
    call str_data_cmp
    test eax, eax
    jz .bfg_qualname

    mov rdi, [rbp - BFG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "__module__"
    call str_data_cmp
    test eax, eax
    jz .bfg_module

    mov rdi, [rbp - BFG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "__self__"
    call str_data_cmp
    test eax, eax
    jz .bfg_self

    mov rdi, [rbp - BFG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "__objclass__"
    call str_data_cmp
    test eax, eax
    jz .bfg_objclass

    mov rdi, [rbp - BFG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "__doc__"
    call str_data_cmp
    test eax, eax
    jz .bfg_doc

    mov rdi, [rbp - BFG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "__text_signature__"
    call str_data_cmp
    test eax, eax
    jz .bfg_text_sig

    xor eax, eax
    pop rbx
    leave
    ret

.bfg_doc:
    ; CPython hides the docstring on a bound Pattern method that takes
    ; the defining class: only the unbound descriptor carries it.
    ; findall and split keep theirs, as do all other bound methods.
    cmp qword [rbx + PyBuiltinObject.func_self], 0
    je .bfg_doc_row
    mov rax, [rbx + PyBuiltinObject.func_owner]
    extern sre_pattern_type
    lea rdx, [rel sre_pattern_type]
    cmp rax, rdx
    jne .bfg_doc_row
    mov rdi, [rbx + PyBuiltinObject.func_name]
    lea rdi, [rdi + PyStrObject.data]
    extern str_data_cmp
    CSTRING rsi, "match"
    call str_data_cmp
    test eax, eax
    jz .bfg_none
    mov rdi, [rbx + PyBuiltinObject.func_name]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "fullmatch"
    call str_data_cmp
    test eax, eax
    jz .bfg_none
    mov rdi, [rbx + PyBuiltinObject.func_name]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "search"
    call str_data_cmp
    test eax, eax
    jz .bfg_none
    mov rdi, [rbx + PyBuiltinObject.func_name]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "sub"
    call str_data_cmp
    test eax, eax
    jz .bfg_none
    mov rdi, [rbx + PyBuiltinObject.func_name]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "subn"
    call str_data_cmp
    test eax, eax
    jz .bfg_none
    mov rdi, [rbx + PyBuiltinObject.func_name]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "finditer"
    call str_data_cmp
    test eax, eax
    jz .bfg_none
    mov rdi, [rbx + PyBuiltinObject.func_name]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "scanner"
    call str_data_cmp
    test eax, eax
    jz .bfg_none
.bfg_doc_row:
    mov rdi, rbx
    call bfg_lookup_doc_row
    test rax, rax
    jz .bfg_ask_wrapped
    mov rdi, [rax + BuiltinDoc.doc]
    jmp .bfg_row_text
.bfg_text_sig:
    mov rdi, rbx
    call bfg_lookup_doc_row
    test rax, rax
    jz .bfg_ask_wrapped
    mov rdi, [rax + BuiltinDoc.sig]
.bfg_row_text:
    test rdi, rdi
    jz .bfg_none
    call str_from_cstr
.bfg_ret_rax:
    pop rbx
    leave
    ret
.bfg_ask_wrapped:
    ; CPython has no such function, so a Python one's own will have to do.
    cmp qword [rbx + PyBuiltinObject.func_kind], BUILTIN_KIND_PYWRAP
    jne .bfg_none
    mov rdi, [rbx + PyBuiltinObject.func_self]
    mov rsi, [rbp - BFG_NAME]
    extern obj_getattr_opt
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    test rax, rax
    jz .bfg_none
    jmp .bfg_ret_rax

.bfg_objclass:
    ; Only method_descriptor and wrapper_descriptor carry __objclass__.
    ; Bound builtin_function_or_method (e.g. "".upper) does NOT.
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, method_descriptor_type
    je .bfg_owner
    IS_TYPE rax, wrapper_descriptor_type
    jne .bfg_no_attr
.bfg_owner:
    mov rax, [rbx + PyBuiltinObject.func_owner]
    test rax, rax
    jz .bfg_no_attr
    INCREF rax
    pop rbx
    leave
    ret
.bfg_no_attr:
    xor eax, eax
    pop rbx
    leave
    ret

.bfg_self:
    ; method_descriptor and wrapper_descriptor have no __self__.
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, method_descriptor_type
    je .bfg_no_attr
    IS_TYPE rax, wrapper_descriptor_type
    je .bfg_no_attr

    ; PYWRAP: return module from sys.modules[func_module] (or builtins module)
    cmp qword [rbx + PyBuiltinObject.func_kind], BUILTIN_KIND_PYWRAP
    je .bfg_self_mod

    ; Bound builtin method: return bound func_self Value directly
    mov rax, [rbx + PyBuiltinObject.func_self]
    test rax, rax
    jz .bfg_self_unbound
    INCREF_V rax, rcx
    pop rbx
    leave
    ret

.bfg_self_unbound:
    test qword [rbx + PyBuiltinObject.func_flags], BF_STATIC
    jnz .bfg_self_none
    mov rax, [rbx + PyBuiltinObject.func_owner]
    test rax, rax
    jz .bfg_self_mod
    INCREF rax
    pop rbx
    leave
    ret

.bfg_self_none:
    LOAD_NONE rax
    pop rbx
    leave
    ret

.bfg_self_mod:
    mov rsi, [rbx + PyBuiltinObject.func_module]
    test rsi, rsi
    jz .bfg_missing
    extern sys_modules_dict
    mov rdi, [rel sys_modules_dict]
    test rdi, rdi
    jz .bfg_missing
    extern dict_get
    call dict_get               ; err: str key lookup in sys.modules cannot raise
    test rax, rax
    jnz .bfg_self_ret
.bfg_missing:
    extern builtins_module_obj
    mov rax, [rel builtins_module_obj]
    test rax, rax
    jz .bfg_no_module
    INCREF rax
.bfg_self_ret:
    pop rbx
    leave
    ret
.bfg_no_module:
    xor eax, eax
    pop rbx
    leave
    ret

.bfg_get:
    ; Only method_descriptor and wrapper_descriptor have __get__.
    ; Bound/unbound builtin_function_or_method answers absent.
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, method_descriptor_type
    je .bfg_get_do
    IS_TYPE rax, wrapper_descriptor_type
    jne .bfg_absent
.bfg_get_do:
    call bfg_get_builtin
    test rax, rax
    jz .bfg_absent
    mov rdi, rax
    mov rsi, rbx
    extern method_new
    call method_new
    test rax, rax
    jz .bfg_absent
    ; Tag the bound __get__ with the descriptor's type (wrapper_descriptor or
    ; method_descriptor) so __text_signature__ / __doc__ lookup resolves it.
    mov rcx, [rbx + PyObject.ob_type]
    mov [rax + PyBuiltinObject.func_owner], rcx
    pop rbx
    leave
    ret

.bfg_absent:
    xor eax, eax
    pop rbx
    leave
    ret


.bfg_name:
    mov rax, [rbx + PyBuiltinObject.func_name]
    test rax, rax
    jz .bfg_none
    INCREF rax
    pop rbx
    leave
    ret

.bfg_qualname:
    ; A method is qualified by the type that owns it, or a bound one by its
    ; receiver's own class.
    cmp qword [rbx + PyBuiltinObject.func_owner], 0
    je .bfg_name
    mov rdi, [rbx + PyBuiltinObject.func_self]
    test rdi, rdi
    jz .bfg_qual_owner
    cmp qword [rbx + PyBuiltinObject.func_kind], BUILTIN_KIND_WRAPPER
    je .bfg_qual_owner
    cmp qword [rbx + PyBuiltinObject.func_kind], BUILTIN_KIND_PYWRAP
    je .bfg_qual_owner
    mov rsi, [rbx + PyBuiltinObject.func_name]
    extern receiver_qualname
    call receiver_qualname      ; err: 0 is the answer then
    pop rbx
    leave
    ret
.bfg_qual_owner:
    mov rdi, [rbx + PyBuiltinObject.func_owner]
    call type_short_name
    mov rsi, rax
    lea rdi, [rbp - BFG_BUF]
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "."
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbx + PyBuiltinObject.func_name]
    test rsi, rsi
    jz .bfg_qual_done
    add rsi, PyStrObject.data
    call rbt_append_cstr
.bfg_qual_done:
    lea rdi, [rbp - BFG_BUF]
    call str_from_cstr_heap
    pop rbx
    leave
    ret

.bfg_module:
    ; method_descriptor and wrapper_descriptor have no __module__.
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, method_descriptor_type
    je .bfg_no_attr
    IS_TYPE rax, wrapper_descriptor_type
    je .bfg_no_attr
    ; PYWRAP returns its module name; bound methods and on-type builtins return None.
    cmp qword [rbx + PyBuiltinObject.func_kind], BUILTIN_KIND_PYWRAP
    je .bfg_mod_check
    cmp qword [rbx + PyBuiltinObject.func_self], 0
    jne .bfg_none
    cmp qword [rbx + PyBuiltinObject.func_owner], 0
    jne .bfg_none
.bfg_mod_check:
    mov rax, [rbx + PyBuiltinObject.func_module]
    test rax, rax
    jz .bfg_mod_default
    INCREF rax
    pop rbx
    leave
    ret
.bfg_mod_default:
    CSTRING rdi, "builtins"
    call str_from_cstr_heap
    pop rbx
    leave
    ret

.bfg_none:
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
END_FUNC builtin_func_getattr

;; ============================================================================
;; type_attr_doc_row(rdi = a static type, rsi = an attribute's name, a C string)
;;   -> rax = its BuiltinDoc, or 0
;;
;; By the type's whole tp_name, then by the last part of it.
;; ============================================================================
TADR_TYPE  equ 8
TADR_NAME  equ 16
TADR_FRAME equ 16               ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL type_attr_doc_row, TADR_FRAME
    mov [rbp - TADR_TYPE], rdi
    mov [rbp - TADR_NAME], rsi
    mov rdi, [rdi + PyTypeObject.tp_name]
    call builtin_doc_lookup
    test rax, rax
    jnz .out
    mov rdi, [rbp - TADR_TYPE]
    call type_short_name
    mov rdi, rax
    mov rsi, [rbp - TADR_NAME]
    call builtin_doc_lookup
.out:
    leave
    ret
END_FUNC type_attr_doc_row

;; ============================================================================
;; type_attr_doc(rdi = a static type, rsi = an attribute's name, a str)
;;   -> rax = its docstring, or None
;; ============================================================================
DEF_FUNC type_attr_doc
    add rsi, PyStrObject.data
    call type_attr_doc_row
    test rax, rax
    jz .none
    mov rdi, [rax + BuiltinDoc.doc]
    test rdi, rdi
    jz .none
    leave
    jmp str_from_cstr
.none:
    LOAD_NONE rax
    leave
    ret
END_FUNC type_attr_doc

;; ============================================================================
;; bfg_lookup_doc_row(rdi = PyBuiltinObject*) -> rax = doc row* or 0
;; Resolves owner cstr (func_owner->tp_name, else func_module, else "") and
;; name cstr (func_name) and queries builtin_doc_lookup.
;; ============================================================================
DEF_FUNC_LOCAL bfg_lookup_doc_row, 8    ; + 1 push = 16-aligned
    push rbx
    mov rbx, rdi
    mov rsi, [rbx + PyBuiltinObject.func_name]
    test rsi, rsi
    jz .bldr_miss
    lea rsi, [rsi + PyStrObject.data]
    mov rdi, [rbx + PyBuiltinObject.func_owner]
    test rdi, rdi
    jz .bldr_try_mod
    call type_attr_doc_row
    jmp .bldr_done
.bldr_try_mod:
    mov rax, [rbx + PyBuiltinObject.func_module]
    test rax, rax
    jz .bldr_empty_owner
    lea rdi, [rax + PyStrObject.data]
    call builtin_doc_lookup
    test rax, rax
    jnz .bldr_done
    mov rsi, [rbx + PyBuiltinObject.func_name]
    lea rsi, [rsi + PyStrObject.data]
.bldr_empty_owner:
    CSTRING rdi, ""
    call builtin_doc_lookup
    jmp .bldr_done
.bldr_miss:
    xor eax, eax
.bldr_done:
    pop rbx
    leave
    ret
END_FUNC bfg_lookup_doc_row

;; ============================================================================
;; builtin_arity_of(rdi = PyBuiltinObject*) -> rax = how CPython counts its
;;   arguments, as BuiltinDoc.arity has it, or 0 when that is not known
;; ============================================================================
DEF_FUNC builtin_arity_of
    call builtin_arity_row
    test rax, rax
    jz .done
    mov rax, [rax + BuiltinDoc.arity]
.done:
    leave
    ret
END_FUNC builtin_arity_of

;; ============================================================================
;; builtin_arity_row(rdi = PyBuiltinObject*) -> rax = its BuiltinDoc, or 0
;; ============================================================================
DEF_FUNC_LOCAL builtin_arity_row, 8     ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call bfg_lookup_doc_row
    test rax, rax
    jz .done
    ; A module's function found under the builtins' empty owner is another
    ; function of that name, unless the module is builtins.
    mov rcx, [rax + BuiltinDoc.owner]
    cmp byte [rcx], 0
    jne .done
    mov rcx, [rbx + PyBuiltinObject.func_module]
    test rcx, rcx
    jz .done
    cmp dword [rcx + PyStrObject.data], 'buil'
    je .done
    xor eax, eax
.done:
    pop rbx
    leave
    ret
END_FUNC builtin_arity_row

;; ============================================================================
;; builtin_check_required(rdi = a PyBuiltinObject with BF_REQUIRED, rsi = the
;;   count of positional arguments, rdx = the names of its keywords, or 0)
;;   -> eax = 0, they include all it must have
;; Fails: -1
;;   "open() missing required argument 'flags' (pos 2)"
;; ============================================================================
BCR_SELF  equ 8
BCR_NPOS  equ 16
BCR_KW    equ 24
BCR_POS   equ 32
BCR_LEN   equ 40
BCR_FRAME equ 40                        ; + 1 push = 48, 16-aligned
DEF_FUNC builtin_check_required, BCR_FRAME
    push rbx                            ; the rest of the names
    mov [rbp - BCR_SELF], rdi
    mov [rbp - BCR_NPOS], rsi
    mov [rbp - BCR_KW], rdx
    mov qword [rbp - BCR_POS], 0
    test rdx, rdx
    jz .names
    cmp qword [rdi + PyBuiltinObject.func_kind], BUILTIN_KIND_PYWRAP
    jne .names
    add rsi, [rdx + PyTupleObject.ob_size]
    mov edx, 1
    call pywrap_check_keywords
    ERR_M1 .done
    mov rdi, [rbp - BCR_SELF]
.names:
    call builtin_arity_row
    mov rbx, [rax + BuiltinDoc.required]
.name:
    xor ecx, ecx
.length:
    mov al, [rbx + rcx]
    test al, al
    jz .measured
    cmp al, ','
    je .measured
    inc rcx
    jmp .length
.measured:
    mov [rbp - BCR_LEN], rcx
    mov rax, [rbp - BCR_POS]
    inc qword [rbp - BCR_POS]
    cmp rax, [rbp - BCR_NPOS]
    jl .given
    mov rdx, [rbp - BCR_KW]
    test rdx, rdx
    jz .missing
    mov r8, [rdx + PyTupleObject.ob_size]
    mov rdx, [rdx + PyTupleObject.ob_item]
.keyword:
    dec r8
    js .missing
    mov rdi, [rdx + r8*8]
    mov rcx, [rbp - BCR_LEN]
    cmp [rdi + PyStrObject.ob_size], rcx
    jne .keyword
    add rdi, PyStrObject.data
    mov rsi, rbx
    repe cmpsb
    jne .keyword
.given:
    add rbx, [rbp - BCR_LEN]
    inc rbx
    cmp byte [rbx - 1], 0
    jne .name
    xor eax, eax
    jmp .done
.missing:
    mov rdi, rbx
    mov rsi, [rbp - BCR_LEN]
    extern str_new_heap
    call str_new_heap
    mov rbx, rax
    mov rdx, [rbp - BCR_SELF]
    mov rdx, [rdx + PyBuiltinObject.func_name]
    mov rcx, rax
    mov r8, [rbp - BCR_POS]
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "%S() missing required argument '%S' (pos %d)"
    call exc_format
    mov rdi, rbx
    call obj_decref
    mov eax, -1
.done:
    pop rbx
    leave
    ret
END_FUNC builtin_check_required

;; ============================================================================
;; builtin_keyword_row(rdi = PyBuiltinObject*) -> rax = the upper half of its
;;   func_flags, which it looks up once
;; ============================================================================
DEF_FUNC_LOCAL builtin_keyword_row, 8   ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov eax, [rbx + PyBuiltinObject.func_flags + BF_ROW_SHIFT / 8]
    test eax, eax
    jnz .out
    ; Of a class's own function, whether the class comes first varies; a
    ; wrapped Python function checks for itself.
    cmp qword [rbx + PyBuiltinObject.func_kind], BUILTIN_KIND_ON_TYPE
    jae .none
    call builtin_arity_row
    test rax, rax
    jz .none
    cmp qword [rax + BuiltinDoc.params], 0
    je .none
    extern builtins_doc_table
    lea rcx, [rel builtins_doc_table]
    sub rax, rcx
    xor edx, edx
    mov ecx, BuiltinDoc_size
    div rcx
    add rax, 2
    jmp .found
.none:
    mov eax, 1
.found:
    mov rcx, rax
    shl rcx, BF_ROW_SHIFT
    lock or [rbx + PyBuiltinObject.func_flags], rcx
.out:
    pop rbx
    leave
    ret
END_FUNC builtin_keyword_row

;; ============================================================================
;; builtin_check_keywords(rdi = PyBuiltinObject*, rsi = args, self included,
;;   rdx = nargs, keyword values included) -> eax = 0, it takes the keywords
;;   pending as far as is known
;; Fails: -1, and none are pending
;; ============================================================================
BCK_ARGS  equ 8
BCK_NARGS equ 16
BCK_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC builtin_check_keywords, BCK_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - BCK_ARGS], rsi
    mov [rbp - BCK_NARGS], rdx
    call builtin_keyword_row
    sub rax, 2
    js .fits
    imul rax, rax, BuiltinDoc_size
    lea rcx, [rel builtins_doc_table]
    mov rdx, [rcx + rax + BuiltinDoc.params]
    mov rdi, [rbp - BCK_ARGS]
    mov rsi, [rbp - BCK_NARGS]
    call builtin_takes_self
    lea rdi, [rdi + rax*8]
    sub rsi, rax
    extern clinic_check
    call clinic_check                   ; err: -1 is this function's too
    jmp .out
.fits:
    xor eax, eax
.out:
    pop rbx
    leave
    ret
END_FUNC builtin_check_keywords

;; ============================================================================
;; builtin_call_by_name(rdi = a PyBuiltinObject without BF_KWARGS, rsi = args,
;;   self included, rdx = nargs, keyword values included, ecx = 1 if it is
;;   bound) -> rax = what it returns
;; Fails: 0
;;
;; Put the keywords pending where the function reads its arguments, which are
;; all positional to it.  It finds 0 for a parameter left out before one that
;; was given: only the hex() methods have two that may be.
;; ============================================================================
BBN_ARGS  equ 8
BBN_NARGS equ 16
BBN_BOUND equ 24
BBN_SPEC  equ 32
BBN_SELF  equ 40 + 32 * 8               ; self, then what clinic_bind fills in
BBN_FRAME equ BBN_SELF                  ; + 1 push = 304, 16-aligned
DEF_FUNC builtin_call_by_name, BBN_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - BBN_ARGS], rsi
    mov [rbp - BBN_NARGS], rdx
    mov [rbp - BBN_BOUND], rcx
    call builtin_keyword_row
    sub rax, 2
    js .none_taken
    imul rax, rax, BuiltinDoc_size
    lea rcx, [rel builtins_doc_table]
    mov rdx, [rcx + rax + BuiltinDoc.params]
    mov rax, [rdx + ClinicSpec.maxpos]
    cmp rax, [rdx + ClinicSpec.total]
    jne .none_taken
    mov [rbp - BBN_SPEC], rdx
    mov rdi, [rbp - BBN_ARGS]
    mov rsi, [rbp - BBN_NARGS]
    mov rax, [rdi]
    mov [rbp - BBN_SELF], rax
    call builtin_takes_self
    lea rdi, [rdi + rax*8]
    sub rsi, rax
    mov [rbp - BBN_ARGS], rax
    lea rcx, [rbp - BBN_SELF + 8]
    extern clinic_bind
    call clinic_bind
    ERR_M1 .failed
    mov rax, [rbp - BBN_SPEC]
    mov rax, [rax + ClinicSpec.total]
.last:
    cmp qword [rbp - BBN_SELF + rax*8], 0
    jne .counted
    dec rax
    jnz .last
.counted:
    mov rcx, [rbp - BBN_ARGS]           ; 1 when there is a self
    lea rsi, [rax + rcx]
    lea rdi, [rbp - BBN_SELF + 8]
    shl rcx, 3
    sub rdi, rcx
    mov rdx, rbx
    call [rbx + PyBuiltinObject.func_ptr]
.out:
    pop rbx
    leave
    ret
.failed:
    RET_NULL
    jmp .out
.none_taken:
    mov rdi, rbx
    mov rsi, [rbp - BBN_BOUND]
    extern set_builtin_no_kwargs
    call set_builtin_no_kwargs          ; its 0 is ours
    jmp .out
END_FUNC builtin_call_by_name

;; builtin_takes_self(rbx = PyBuiltinObject*) -> rax = 1 if the first argument is
;;   a self, which its parameters do not count, else 0
;; ABI: leaf
;; No other register changes.
DEF_FUNC_BARE_LOCAL builtin_takes_self
    xor eax, eax
    cmp qword [rbx + PyBuiltinObject.func_owner], 0
    je .out
    test qword [rbx + PyBuiltinObject.func_flags], BF_STATIC
    setz al
.out:
    ret
END_FUNC builtin_takes_self

;; ============================================================================
;; builtin_resolve_arity(rdi = PyBuiltinObject*, max_args BUILTIN_MAX_UNKNOWN)
;;   -> nothing; its counts are CPython's, or it is marked as having no limit
;; ============================================================================
BRA_ROW   equ 8
BRA_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC builtin_resolve_arity, BRA_FRAME
    push rbx
    mov rbx, rdi
    cmp qword [rbx + PyBuiltinObject.func_kind], BUILTIN_KIND_ON_TYPE
    je .unlimited                       ; whether a class comes first varies
    call builtin_arity_row
    test rax, rax
    jz .unlimited
    mov [rbp - BRA_ROW], rax
    mov rax, [rax + BuiltinDoc.arity]
    test rax, rax
    jz .unlimited
    mov ecx, eax
    and ecx, BAR_STYLE
    test eax, BAR_NO_KEYWORDS
    jz .keywords
    lock and qword [rbx + PyBuiltinObject.func_flags], ~BF_KWARGS
.keywords:
    test ecx, ecx
    jz .unlimited                       ; nothing but how it refuses them
    mov rdx, rax
    shr rax, BAR_LIMIT_SHIFT
    and eax, 0xffffff
    cmp qword [rbx + PyBuiltinObject.func_owner], 1
    sbb rax, -1                         ; self counts
    cmp ecx, BAR_EXPECTED
    je .fewest
    cmp ecx, BAR_AT_MOST
    je .fewest
    mov [rbx + PyBuiltinObject.min_args], rax
    jmp .store
.fewest:
    shr rdx, BAR_MIN_SHIFT
    movzx edx, dl
    sub rdx, 1
    jbe .store                          ; not known, or none
    cmp qword [rbx + PyBuiltinObject.min_args], 0
    jne .store
    mov rcx, [rbp - BRA_ROW]
    cmp qword [rcx + BuiltinDoc.required], 0
    je .fewest_counted
    cmp qword [rbx + PyBuiltinObject.func_owner], 0
    jne .store                          ; a method sees to it itself
    lock or qword [rbx + PyBuiltinObject.func_flags], BF_REQUIRED
.fewest_counted:
    cmp qword [rbx + PyBuiltinObject.func_owner], 1
    sbb rdx, -1
    mov [rbx + PyBuiltinObject.min_args], rdx
    jmp .store
.unlimited:
    mov rax, -1
.store:
    mov [rbx + PyBuiltinObject.max_args], rax
    pop rbx
    leave
    ret
END_FUNC builtin_resolve_arity
;; ============================================================================
;; bfg_get_builtin() -> rax = the shared `__get__` builtin, borrowed, or 0
;;
;; One shared object for the process, bound to each descriptor on demand.
;; Kept out of builtin_func_type's tp_dict because a type dict is shared by
;; every instance and cannot distinguish a descriptor from a plain function.
;; ============================================================================
DEF_FUNC_LOCAL bfg_get_builtin
    mov rax, [rel bfg_get_cached]
    test rax, rax
    jnz .bgb_done
    lea rdi, [rel builtin_func_method_get]
    CSTRING rsi, "__get__"
    call builtin_func_new
    test rax, rax
    jz .bgb_done
    mov [rel bfg_get_cached], rax
.bgb_done:
    leave
    ret
END_FUNC bfg_get_builtin


;; ============================================================================
;; builtin_func_dealloc(PyObject *self)
;;   -> void; releases func_name and frees the object
;;
;; Free the builtin function wrapper
;; ============================================================================
global builtin_func_dealloc
DEF_FUNC builtin_func_dealloc, 8            ; 1 push, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    ; DECREF the name string
    mov rdi, [rbx + PyBuiltinObject.func_name]
    test rdi, rdi
    jz .no_name
    call obj_decref
.no_name:
    mov rdi, [rbx + PyBuiltinObject.func_module]
    test rdi, rdi
    jz .no_mod
    call obj_decref
.no_mod:
    mov rdi, [rbx + PyBuiltinObject.func_self]
    XDECREF_V rdi, rax

    ; Free the GC-allocated object
    mov rdi, rbx
    extern gc_dealloc
    call gc_dealloc

    pop rbx
    leave
    ret
END_FUNC builtin_func_dealloc

;; ============================================================================
;; builtin_func_traverse(rdi = PyBuiltinObject*, r14 = visitproc) -> void
;; ============================================================================
global builtin_func_traverse
DEF_FUNC builtin_func_traverse, 8      ; + 1 push = 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyBuiltinObject.func_self]
    VISIT_V rdi, rax
    pop rbx
    leave
    ret
END_FUNC builtin_func_traverse

;; ============================================================================
;; builtin_func_clear(rdi = PyBuiltinObject*) -> void
;; ============================================================================
global builtin_func_clear
DEF_FUNC builtin_func_clear, 8         ; + 1 push = 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyBuiltinObject.func_self]
    mov qword [rbx + PyBuiltinObject.func_self], 0
    XDECREF_V rdi, rax
    pop rbx
    leave
    ret
END_FUNC builtin_func_clear

;; ============================================================================
;; bound_builtin_new(rdi = PyBuiltinObject *descr, rsi = Value self)
;;   -> rax = a new bound PyBuiltinObject* (owned): a builtin_method when the
;;      method is told its defining class, else a builtin_function_or_method
;; ============================================================================
global bound_builtin_new
DEF_FUNC bound_builtin_new, 8          ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi                        ; descr
    mov r12, rsi                        ; self Value
    cmp qword [rbx + PyBuiltinObject.max_args], BUILTIN_MAX_UNKNOWN
    jne .bbn_counted                    ; what is copied is the answer
    call builtin_resolve_arity
.bbn_counted:
    test qword [rbx + PyBuiltinObject.func_flags], BF_BOUND
    jnz .bbn_settled
    mov rdi, rbx
    call builtin_arity_of
    mov ecx, BF_BOUND
    bt rax, BAR_DEFINING_BIT
    jnc .bbn_settle
    mov ecx, BF_BOUND | BF_DEFINING
.bbn_settle:
    lock or [rbx + PyBuiltinObject.func_flags], rcx
    mov rdi, rbx
    call builtin_keyword_row
.bbn_settled:

    mov edi, PyBuiltinObject_size
    lea rsi, [rel builtin_func_type]
    lea rax, [rel builtin_method_type]
    test qword [rbx + PyBuiltinObject.func_flags], BF_DEFINING
    cmovnz rsi, rax
    extern gc_alloc
    call gc_alloc
    mov r13, rax

    mov rax, [rbx + PyBuiltinObject.func_flags]
    mov [r13 + PyBuiltinObject.func_flags], rax
    mov rax, [rbx + PyBuiltinObject.func_name]
    mov [r13 + PyBuiltinObject.func_name], rax
    test rax, rax
    jz .bbn_no_name
    INCREF rax
.bbn_no_name:
    mov rax, [rbx + PyBuiltinObject.func_ptr]
    mov [r13 + PyBuiltinObject.func_ptr], rax
    mov rax, [rbx + PyBuiltinObject.min_args]
    mov [r13 + PyBuiltinObject.min_args], rax
    mov rax, [rbx + PyBuiltinObject.max_args]
    mov [r13 + PyBuiltinObject.max_args], rax
    mov rax, [rbx + PyBuiltinObject.func_owner]
    mov [r13 + PyBuiltinObject.func_owner], rax
    mov rax, [rbx + PyBuiltinObject.func_kind]
    mov [r13 + PyBuiltinObject.func_kind], rax
    mov rax, [rbx + PyBuiltinObject.func_module]
    mov [r13 + PyBuiltinObject.func_module], rax
    test rax, rax
    jz .bbn_no_mod
    INCREF rax
.bbn_no_mod:
    mov [r13 + PyBuiltinObject.func_self], r12
    INCREF_V r12, rax

    mov rdi, r13
    extern gc_track
    call gc_track

    mov rax, r13
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC bound_builtin_new

;; ============================================================================
;; pywrap_call(rdi = args, rsi = nargs, rdx = the PyBuiltinObject) -> rax = what
;;   the Python function it wraps returns
;; Fails: 0
;; ============================================================================
PWC_ARGS  equ 8
PWC_NARGS equ 16
PWC_SELF  equ 24
PWC_FRAME equ 32
DEF_FUNC_BARE_LOCAL pywrap_call
    cmp qword [gs:ThreadState.kw_names_pending], 0
    jne .keywords
    xchg rdi, rdx
    xchg rsi, rdx
.call:
    mov rdi, [rdi + PyBuiltinObject.func_self]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_call]
    jmp rax
.keywords:
    push rbp
    mov rbp, rsp
    sub rsp, PWC_FRAME
    mov [rbp - PWC_ARGS], rdi
    mov [rbp - PWC_NARGS], rsi
    mov [rbp - PWC_SELF], rdx
    mov rdi, rdx
    xor edx, edx
    call pywrap_check_keywords
    ERR_M1 .refused
    mov rdi, [rbp - PWC_SELF]
    mov rsi, [rbp - PWC_ARGS]
    mov rdx, [rbp - PWC_NARGS]
    leave
    jmp .call
.refused:
    RET_NULL
    mov [gs:ThreadState.kw_names_pending], rax
    leave
    ret
END_FUNC pywrap_call

;; ============================================================================
;; pywrap_check_keywords(rdi = the PyBuiltinObject, rsi = nargs, keyword values
;;   included, edx = 1 to check no more than that count) -> rax = 0, the
;;   function takes the keywords pending
;; Fails: -1, worded as Argument Clinic does
;; ============================================================================
PCK_NARGS equ 8
PCK_NPOS  equ 16
PCK_TOTAL equ 24                        ; how many parameters it has
PCK_FIRST equ 32                        ; the first one that has a name
PCK_UNKNOWN equ 40                      ; the first keyword it has not, or -1
PCK_FRAME equ 48                        ; + 4 pushes = 80, 16-aligned
DEF_FUNC_LOCAL pywrap_check_keywords, PCK_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r12, [gs:ThreadState.kw_names_pending]
    mov [rbp - PCK_NARGS], rsi
    sub rsi, [r12 + PyTupleObject.ob_size]
    mov [rbp - PCK_NPOS], rsi
    mov rax, [rbx + PyBuiltinObject.func_self]
    mov r13, [rax + PyFuncObject.func_code]
    test dword [r13 + PyCodeObject.co_flags], CO_VARKEYWORDS | CO_VARARGS
    jnz .fits                           ; what it takes, it says itself
    mov eax, [r13 + PyCodeObject.co_posonlyargcount]
    mov [rbp - PCK_FIRST], rax
    mov eax, [r13 + PyCodeObject.co_argcount]
    add eax, [r13 + PyCodeObject.co_kwonlyargcount]
    mov [rbp - PCK_TOTAL], rax
    cmp [rbp - PCK_NARGS], rax
    jg .too_many
    test edx, edx
    jnz .fits

    mov qword [rbp - PCK_UNKNOWN], -1
    mov r14, [r12 + PyTupleObject.ob_size]      ; which keyword, last first
.keyword:
    dec r14
    js .checked
    mov rdi, [r12 + PyTupleObject.ob_item]
    mov rdi, [rdi + r14*8]
    call .parameter
    cmp rax, [rbp - PCK_NPOS]
    jl .twice
    cmp rax, [rbp - PCK_TOTAL]
    jl .keyword
    mov [rbp - PCK_UNKNOWN], r14
    jmp .keyword
.checked:
    mov r14, [rbp - PCK_UNKNOWN]
    test r14, r14
    jns .unknown
.fits:
    xor eax, eax
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

    ; rdi = a keyword -> rax = the index of the parameter, or their number
.parameter:
    mov r8, [rbp - PCK_FIRST]
    mov r9, [r13 + PyCodeObject.co_localsplusnames]
    mov r9, [r9 + PyTupleObject.ob_item]
.compare:
    cmp r8, [rbp - PCK_TOTAL]
    jge .compared
    mov rsi, [r9 + r8*8]
    mov rcx, [rdi + PyStrObject.ob_size]
    cmp rcx, [rsi + PyStrObject.ob_size]
    jne .differs
    mov rdx, rdi
    add rdi, PyStrObject.data
    add rsi, PyStrObject.data
    repe cmpsb
    mov rdi, rdx
    je .compared
.differs:
    inc r8
    jmp .compare
.compared:
    mov rax, r8
    ret

.unknown:
    mov rdx, [r12 + PyTupleObject.ob_item]
    mov rdx, [rdx + r14*8]
    mov rcx, [rbx + PyBuiltinObject.func_name]
    CSTRING rsi, "'%S' is an invalid keyword argument for %S()"
    jmp .raise
.twice:
    mov rcx, [r12 + PyTupleObject.ob_item]
    mov rcx, [rcx + r14*8]
    mov rdx, [rbx + PyBuiltinObject.func_name]
    lea r8, [rax + 1]
    CSTRING rsi, "argument for %S() given by name ('%S') and position (%d)"
    jmp .raise
.too_many:
    mov rdx, [rbx + PyBuiltinObject.func_name]
    mov rcx, rax
    CSTRING r8, "s"
    cmp rcx, 1
    jne .plural
    CSTRING r8, ""
.plural:
    mov r9, [rbp - PCK_NARGS]
    CSTRING rsi, "%S() takes at most %d argument%s (%d given)"
    cmp qword [rbp - PCK_NPOS], 0
    jne .raise
    CSTRING rsi, "%S() takes at most %d keyword argument%s (%d given)"
.raise:
    lea rdi, [rel exc_TypeError_type]
    call exc_format
    mov rax, -1
    jmp .out
END_FUNC pywrap_check_keywords

;; ============================================================================
;; builtin_pywrap_new(rdi = PyObject *pyfunc, rsi = PyStrObject *modname,
;;                    rdx = PyStrObject *name)
;;   -> rax = builtin_func_type PyBuiltinObject* wrapping pyfunc (non-binding)
;; ============================================================================
global builtin_pywrap_new
DEF_FUNC builtin_pywrap_new             ; + 4 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    push r14
    mov r14, rdx                        ; name
    mov rbx, rdi                        ; pyfunc
    mov r12, rsi                        ; modname

    mov edi, PyBuiltinObject_size
    lea rsi, [rel builtin_func_type]
    call gc_alloc
    mov r13, rax

    mov qword [r13 + PyBuiltinObject.func_flags], BF_KWARGS
    lea rax, [rel pywrap_call]
    mov [r13 + PyBuiltinObject.func_ptr], rax
    mov qword [r13 + PyBuiltinObject.min_args], 0
    mov qword [r13 + PyBuiltinObject.max_args], BUILTIN_MAX_UNKNOWN
    mov qword [r13 + PyBuiltinObject.func_owner], 0
    mov qword [r13 + PyBuiltinObject.func_kind], BUILTIN_KIND_PYWRAP
    mov [r13 + PyBuiltinObject.func_self], rbx
    INCREF_V rbx, rax

    INCREF r14
    mov [r13 + PyBuiltinObject.func_name], r14
    INCREF r12
    mov [r13 + PyBuiltinObject.func_module], r12
    mov rdi, r13
    call gc_track

    mov rax, r13
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC builtin_pywrap_new

;; ============================================================================
;; builtin_func_hash(rdi = PyBuiltinObject*) -> rax = int64 hash
;; ============================================================================
global builtin_func_hash
DEF_FUNC builtin_func_hash, 8          ; + 1 push = 16-aligned
    push rbx
    mov rbx, rdi
    extern object_hash
    cmp qword [rbx + PyBuiltinObject.func_kind], BUILTIN_KIND_PYWRAP
    je .bfh_plain
    mov rdi, [rbx + PyBuiltinObject.func_self]
    test rdi, rdi
    jz .bfh_plain
    ; Bound builtin: hash(func_self addr) ^ hash(func_ptr)
    xor edx, edx
    call object_hash
    push rax
    sub rsp, 8
    mov rdi, [rbx + PyBuiltinObject.func_ptr]
    xor edx, edx
    call object_hash
    add rsp, 8
    pop rcx
    xor rax, rcx
    cmp rax, -1
    jne .bfh_out
    mov rax, -2
    jmp .bfh_out
.bfh_plain:
    mov rdi, rbx
    xor edx, edx
    call object_hash
.bfh_out:
    pop rbx
    leave
    ret
END_FUNC builtin_func_hash

;; ============================================================================
;; builtin_func_richcompare(rdi = left, rsi = right, edx = op) -> Value or 0
;; ============================================================================
global builtin_func_richcompare
DEF_FUNC builtin_func_richcompare
    cmp edx, PY_EQ
    je .bfrc_chk
    cmp edx, PY_NE
    jne .bfrc_notimpl
.bfrc_chk:
    V_TEST_PTR rsi, rax
    ja .bfrc_notimpl
    mov rax, [rsi + PyObject.ob_type]
    IS_BUILTIN_TYPE rax
    jne .bfrc_notimpl
    ; Pointer equality always matches
    cmp rdi, rsi
    je .bfrc_true
    ; Two bound builtins (non-PYWRAP) match iff func_ptr and func_self match
    cmp qword [rdi + PyBuiltinObject.func_kind], BUILTIN_KIND_PYWRAP
    je .bfrc_false
    cmp qword [rsi + PyBuiltinObject.func_kind], BUILTIN_KIND_PYWRAP
    je .bfrc_false
    mov rax, [rdi + PyBuiltinObject.func_self]
    test rax, rax
    jz .bfrc_false
    cmp rax, [rsi + PyBuiltinObject.func_self]
    jne .bfrc_false
    mov rax, [rdi + PyBuiltinObject.func_ptr]
    cmp rax, [rsi + PyBuiltinObject.func_ptr]
    jne .bfrc_false
.bfrc_true:
    cmp edx, PY_EQ
    je .bfrc_ret_true
    jmp .bfrc_ret_false
.bfrc_false:
    cmp edx, PY_EQ
    je .bfrc_ret_false
.bfrc_ret_true:
    extern bool_true
    lea rax, [rel bool_true]
    INCREF rax
    leave
    ret
.bfrc_ret_false:
    extern bool_false
    lea rax, [rel bool_false]
    INCREF rax
    leave
    ret
.bfrc_notimpl:
    xor eax, eax
    leave
    ret
END_FUNC builtin_func_richcompare

;; ============================================================================
;; builtin_func_repr(PyObject *self) -> PyObject*
;; Returns "<built-in function len>", "<method 'bit_length' of 'int'
;; objects>" or "<slot wrapper '__add__' of 'int' objects>", depending on
;; func_kind.
;;
;; Formats the full CPython repr rather than returning bare func_name: the
;; stdlib classifies callables by repr, and the three forms correspond to three
;; distinct CPython types.
;; ============================================================================
BFR_BUF   equ 264           ; the composed repr; two 80-char names plus text
BFR_FRAME equ 280            ; + 1 push = 288, 16-aligned
extern rbt_append_cstr
;; ============================================================================
;; builtin_func_repr(rdi = the PyBuiltinObject)
;;   -> rax = a str, owned, or 0 with an exception pending
;;
;; Four wordings, chosen by func_kind, because that is what says which of
;; CPython's four callable types this one object is standing in for:
;;   <built-in function len>
;;   <method 'append' of 'list' objects>
;;   <slot wrapper '__add__' of 'int' objects>
;;   <built-in method upper of str object at 0x...>
;; ============================================================================
global builtin_func_repr
DEF_FUNC builtin_func_repr, BFR_FRAME
    push rbx
    mov rbx, rdi

    mov rax, [rbx + PyBuiltinObject.func_name]
    test rax, rax
    jz .fallback

    ; PYWRAP: "<built-in function <name>>"
    cmp qword [rbx + PyBuiltinObject.func_kind], BUILTIN_KIND_PYWRAP
    je .plain

    ; Bound builtin method (func_self != 0):
    ; "<built-in method <name> of <type(self)> object at 0xADDR>"
    cmp qword [rbx + PyBuiltinObject.func_self], 0
    jne .bound_repr

    mov rcx, [rbx + PyBuiltinObject.func_owner]
    test rcx, rcx
    jz .plain

    ; A classmethod's or staticmethod's callable, reached without binding:
    ; "<built-in method maketrans of type object at 0x...>", naming the type
    ; it was found on.  method_repr has the same form for the bound case.
    cmp qword [rbx + PyBuiltinObject.func_kind], BUILTIN_KIND_ON_TYPE
    je .on_type

    ; "<method '" or "<slot wrapper '"
    lea rdi, [rbp - BFR_BUF]
    lea rsi, [rel bfr_method_open]
    cmp qword [rbx + PyBuiltinObject.func_kind], BUILTIN_KIND_WRAPPER
    jne .have_open
    lea rsi, [rel bfr_wrapper_open]
.have_open:
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbx + PyBuiltinObject.func_name]
    add rsi, PyStrObject.data
    call rbt_append_cstr
    mov rdi, rax
    lea rsi, [rel bfr_of]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbx + PyBuiltinObject.func_owner]
    mov rsi, [rsi + PyTypeObject.tp_name]
    call rbt_append_cstr
    mov rdi, rax
    lea rsi, [rel bfr_objects]
    call rbt_append_cstr
    lea rdi, [rbp - BFR_BUF]
    call str_from_cstr
    pop rbx
    leave
    ret

.on_type:
    lea rdi, [rbp - BFR_BUF]
    lea rsi, [rel bfr_on_type_open]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbx + PyBuiltinObject.func_name]
    add rsi, PyStrObject.data
    call rbt_append_cstr
    mov rdi, rax
    lea rsi, [rel bfr_of_type_object]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbx + PyBuiltinObject.func_owner]
    extern obj_repr_address
    call obj_repr_address       ; writes " at 0xADDR>"
    lea rdi, [rbp - BFR_BUF]
    call str_from_cstr
    pop rbx
    leave
    ret

.bound_repr:
    lea rdi, [rbp - BFR_BUF]
    lea rsi, [rel bfr_on_type_open]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbx + PyBuiltinObject.func_name]
    add rsi, PyStrObject.data
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, " of "
    call rbt_append_cstr
    push rax
    sub rsp, 8
    mov rdi, [rbx + PyBuiltinObject.func_self]
    extern value_type
    call value_type
    mov rsi, [rax + PyTypeObject.tp_name]
    add rsp, 8
    pop rdi
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, " object"
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbx + PyBuiltinObject.func_self]
    call obj_repr_address       ; writes " at 0xADDR>"
    lea rdi, [rbp - BFR_BUF]
    call str_from_cstr
    pop rbx
    leave
    ret

.plain:
    lea rdi, [rbp - BFR_BUF]
    lea rsi, [rel bfr_function_open]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbx + PyBuiltinObject.func_name]
    add rsi, PyStrObject.data
    call rbt_append_cstr
    mov rdi, rax
    lea rsi, [rel bfr_close]
    call rbt_append_cstr
    lea rdi, [rbp - BFR_BUF]
    call str_from_cstr
    pop rbx
    leave
    ret

.fallback:
    lea rdi, [rel builtin_func_repr_unknown_str]
    call str_from_cstr
    pop rbx
    leave
    ret
END_FUNC builtin_func_repr

;; ============================================================================
;; type_stamp_methods(rdi = a type whose tp_dict is complete)
;;
;; Walks the type's dict and tells every PyBuiltinObject in it which type it
;; belongs to and which of CPython's three descriptor kinds it is.  Called
;; once per type from methods_init, after the dict is stored.
;;
;; A stamp rather than an argument on each of the three hundred registration
;; sites, and it also catches the methods a shared helper registered -- the
;; set/frozenset table, the DEF_DUNDER_* generators -- which no per-site
;; argument would have reached without touching every one of them.
;;
;; Only a bare PyBuiltinObject is stamped.  A staticmethod or classmethod
;; wrapper is skipped, which is right: CPython reprs those differently again,
;; and with an address this tree does not print.
;; ============================================================================
TSM_TYPE  equ 8
TSM_FRAME equ 32            ; + 2 pushes = 8 + 32 + 16 = 56, not 16-aligned
;;   -> void; writes func_owner and func_kind onto everything the dict holds
;;
global type_stamp_methods
DEF_FUNC type_stamp_methods, TSM_FRAME
    push rbx
    push r12
    mov [rbp - TSM_TYPE], rdi
    mov rbx, [rdi + PyTypeObject.tp_dict]
    test rbx, rbx
    jz .tsm_done

    ; __hash__ is None where there is no hash to have, for whoever asks by name
    ; -- on the first type to have none, as any other dunder.
    CMP_SYM qword [rdi + PyTypeObject.tp_hash], hash_not_implemented
    jne .tsm_hashed
    mov rcx, [rdi + PyTypeObject.tp_base]
    test rcx, rcx
    jz .tsm_no_hash
    CMP_SYM qword [rcx + PyTypeObject.tp_hash], hash_not_implemented
    je .tsm_hashed
.tsm_no_hash:
    mov rdi, rbx
    lea rsi, [rel mn___hash__]
    call dict_add_none
.tsm_hashed:
    OBJ_LOCK rbx

    mov r12, [rbx + PyDictObject.entries]
    test r12, r12
    jz .tsm_unlock_done
    mov rcx, [rbx + PyDictObject.capacity]
    xor r8d, r8d
.tsm_loop:
    cmp r8, rcx
    jge .tsm_unlock_done
    mov rax, r8
    imul rax, DICT_ENTRY_SIZE
    add rax, r12
    mov rdx, [rax + DictEntry.key]
    test rdx, rdx
    jz .tsm_next
    mov rax, [rax + DictEntry.value]
    V_TEST_PTR rax, r9
    ja .tsm_next                ; an immediate is not a method
    extern getset_descr_type
    IS_OBJ_TYPE rax, getset_descr_type
    je .tsm_getset
    extern classmethod_type
    IS_OBJ_TYPE rax, classmethod_type
    je .tsm_on_type
    extern classmethod_descriptor_type
    IS_OBJ_TYPE rax, classmethod_descriptor_type
    je .tsm_on_type
    extern staticmethod_type
    IS_OBJ_TYPE rax, staticmethod_type
    je .tsm_on_type
    lea r9, [rel builtin_func_type]
    cmp [rax + PyObject.ob_type], r9
    jne .tsm_next
    cmp qword [rax + PyBuiltinObject.func_owner], 0
    jne .tsm_next               ; a shared body keeps its first owner
    cmp qword [rax + PyBuiltinObject.func_kind], BUILTIN_KIND_ON_TYPE
    jne .tsm_kind               ; not a __new__
    mov rdx, [rbp - TSM_TYPE]
    mov [rax + PyBuiltinObject.func_owner], rdx
    jmp .tsm_next
.tsm_kind:

    push rcx
    push r8
    push rax
    sub rsp, 8
    mov rdi, [rbp - TSM_TYPE]
    mov rsi, [rax + PyBuiltinObject.func_name]
    call builtin_kind_of
    mov r8d, edx                ; what a slot wrapper takes
    add rsp, 8
    pop rdx                     ; the builtin
    mov rcx, [rbp - TSM_TYPE]
    mov [rdx + PyBuiltinObject.func_owner], rcx
    mov [rdx + PyBuiltinObject.func_kind], rax
    cmp rax, BUILTIN_KIND_METHOD
    jne .tsm_chk_wrap
    lea r9, [rel method_descriptor_type]
    mov [rdx + PyObject.ob_type], r9
    jmp .tsm_typed
.tsm_chk_wrap:
    cmp rax, BUILTIN_KIND_WRAPPER
    jne .tsm_typed
    lea r9, [rel wrapper_descriptor_type]
    mov [rdx + PyObject.ob_type], r9
    ; Its arguments, self included, are the slot's to say.
    cmp r8d, WRAP_ANY
    je .tsm_typed
    lea r9, [rel tsm_wrapper_args]
    movzx eax, byte [r9 + r8*2]
    mov [rdx + PyBuiltinObject.min_args], rax
    movzx eax, byte [r9 + r8*2 + 1]
    mov [rdx + PyBuiltinObject.max_args], rax
.tsm_typed:
    pop r8
    pop rcx
    mov r12, [rbx + PyDictObject.entries]
    jmp .tsm_next
.tsm_on_type:
    ; int.from_bytes, float.fromhex, dict.fromkeys and str.maketrans are
    ; builtins wrapped in a classmethod or a staticmethod, and skipping the
    ; wrapper left the builtin inside unstamped -- so a bound one reprd as
    ; "<bound method from_bytes of <class 'int'>>" and an unbound one as
    ; "<built-in function maketrans>", where CPython says "<built-in method
    ; from_bytes of type object at 0x...>" for both.  Reach through and stamp
    ; the callable.  The two wrappers keep cm_callable and sm_callable at the
    ; same offset, which is why one arm serves both.
    mov rdx, [rax + PyClassMethodObject.cm_callable]
    test rdx, rdx
    jz .tsm_next
    IS_OBJ_TYPE rdx, builtin_func_type
    jne .tsm_next
    cmp qword [rdx + PyBuiltinObject.func_owner], 0
    jne .tsm_next
    mov r9, [rbp - TSM_TYPE]
    mov [rdx + PyBuiltinObject.func_owner], r9
    mov qword [rdx + PyBuiltinObject.func_kind], BUILTIN_KIND_ON_TYPE
    IS_OBJ_TYPE rax, staticmethod_type
    jne .tsm_next
    or qword [rdx + PyBuiltinObject.func_flags], BF_STATIC
    jmp .tsm_next

.tsm_getset:
    ; A getset carries its owner for the same reason, and for the same repr.
    cmp qword [rax + PyGetSetDescrObject.gs_owner], 0
    jne .tsm_next
    mov rdx, [rbp - TSM_TYPE]
    mov [rax + PyGetSetDescrObject.gs_owner], rdx
.tsm_next:
    inc r8
    jmp .tsm_loop
.tsm_unlock_done:
    OBJ_UNLOCK rbx
    mov rdi, [rbp - TSM_TYPE]
    xor esi, esi
    extern type_fields_to_members
    call type_fields_to_members
    ; Populate __doc__ in static type tp_dicts from builtins_doc_table (skipping
    ; type_type, whose tp_dict holds the __doc__ getset descriptor for classes).
    mov r12, [rbp - TSM_TYPE]
    test dword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .tsm_done
    extern type_type
    lea rax, [rel type_type]
    cmp r12, rax
    je .tsm_done
    ; Do not overwrite an existing __doc__ entry (e.g. getset descriptors
    ; installed by attr_types_init on function, property, builtin, etc.).
    CSTRING rdi, "__doc__"
    extern str_intern_cstr
    call str_intern_cstr
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov rsi, rax
    extern dict_get_str
    call dict_get_str
    test rax, rax
    jz .tsm_doc_absent
    mov rdi, rax
    DECREF_V rdi, rcx
    add rsp, 8
    pop rdi
    call obj_decref
    jmp .tsm_done
.tsm_doc_absent:
    mov rdi, [r12 + PyTypeObject.tp_name]
    test rdi, rdi
    jz .tsm_doc_drop_key
    extern type_doc_row_lookup
    call type_doc_row_lookup
    test rax, rax
    jz .tsm_doc_none
    mov rdi, [rax + BuiltinDoc.doc]
    test rdi, rdi
    jz .tsm_doc_none
    call str_from_cstr_heap
    test rax, rax
    jz .tsm_doc_drop_key
    mov r12, rax                        ; owned doc str
    jmp .tsm_doc_store
.tsm_doc_none:
    ; Static types with no docstring still carry __doc__ = None in tp_dict so
    ; instances (e.g. None) do not inherit object.__doc__.
    LOAD_NONE r12
    INCREF r12
.tsm_doc_store:
    mov rdi, rbx
    mov rsi, [rsp + 8]
    mov rdx, r12
    extern dict_set_str
    call dict_set_str
    mov rdi, r12
    call obj_decref
.tsm_doc_drop_key:
    add rsp, 8
    pop rdi
    call obj_decref
.tsm_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC type_stamp_methods

;; ============================================================================
;; builtin_func_method_get(args, nargs) -- method.__get__(obj[, type])
;;
;; A method descriptor is a NON-data descriptor: hasattr(int.bit_length,
;; '__get__') is True and __set__ is absent, and that pair is exactly how
;; inspect and the enum and dataclasses classifiers tell a method from a
;; getset.  builtin_func_type had no tp_dict, so it answered False to both.
;;
;; The binding itself already happens in op_load_attr; this is the same thing
;; reachable by name.
;; ============================================================================
;;   -> rax = the bound method as a Value, or the descriptor itself when
;;      the instance is None; 0 with an exception pending on a bad arity
;; Fails: 0
;;
global builtin_func_method_get
DEF_FUNC builtin_func_method_get
    mov rcx, rsi
    cmp rcx, 2
    jb .bfg_few
    cmp rcx, 3
    ja .bfg_many
    mov rsi, [rdi + ARG1]       ; the instance
    IS_NONE rsi
    jne .bfg_bind
    cmp rcx, 2
    je .bfg_invalid
    mov rax, [rdi + ARG1 + 8]   ; its type
    IS_NONE rax
    je .bfg_invalid
    xor esi, esi                ; None and a type: the method as it stands
.bfg_bind:
    mov rdi, [rdi]
    leave
    jmp method_descr_tp_descr_get   ; err: 0 is the answer then
.bfg_invalid:
    SET_EXC exc_TypeError_type, "__get__(None, None) is invalid"
    leave
    ret
.bfg_few:
    SET_EXC exc_TypeError_type, " expected at least 1 argument, got 0"
    leave
    ret
.bfg_many:
    lea rdx, [rcx - 1]
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, " expected at most 2 arguments, got %d"
    call exc_format
    leave
    ret
END_FUNC builtin_func_method_get

section .rodata
tsm_wrapper_args:               ; by WRAP_*: the fewest and the most, with self
    db 0, 0,  1, 1,  2, 2,  2, 2,  2, 2,  2, 3,  3, 3
section .text

;; ============================================================================
;; wrapper_wording(rdi = a slot wrapper) -> eax = WRAP_ONE_OR_TWO, WRAP_ONE_GAP
;;   for any other whose messages start with a space, or WRAP_ONE
;; ============================================================================
DEF_FUNC wrapper_wording, 8             ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rsi, [rdi + PyBuiltinObject.func_name]
    mov rdi, [rdi + PyBuiltinObject.func_owner]
    call builtin_kind_of
    mov eax, edx
    cmp edx, WRAP_ONE_OR_TWO
    je .out
    cmp edx, WRAP_TWO
    je .gap
    cmp edx, WRAP_REPEAT
    jne .out
    mov rcx, [rbx + PyBuiltinObject.func_owner]
    mov rcx, [rcx + PyTypeObject.tp_as_sequence]
    test rcx, rcx
    jz .plain
    cmp qword [rcx + PySequenceMethods.sq_repeat], 0
    je .plain
.gap:
    mov eax, WRAP_ONE_GAP
    jmp .out
.plain:
    mov eax, WRAP_ONE
.out:
    pop rbx
    leave
    ret
END_FUNC wrapper_wording

;; ============================================================================
;; builtin_kind_of(rdi = the owning type, rsi = the name string)
;;   -> rax = BUILTIN_KIND_METHOD, or BUILTIN_KIND_WRAPPER and edx = its WRAP_*
;;
;; CPython builds a wrapper_descriptor for every name in its slotdefs table
;; and a method_descriptor for everything else, so the answer is a name
;; lookup -- with two names that go both ways.  dict and set answer
;; __contains__ from a real method and list answers __getitem__ from one,
;; where str, bytes, tuple and range answer both from a slot.
;; ============================================================================
BKO_TYPE  equ 8
BKO_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL builtin_kind_of, BKO_FRAME
    push rbx
    mov [rbp - BKO_TYPE], rdi
    lea rbx, [rsi + PyStrObject.data]

    ; Only a dunder can be a slot wrapper.
    cmp byte [rbx], '_'
    jne .bko_method
    cmp byte [rbx + 1], '_'
    jne .bko_method

    ; The two names that go both ways, each with its own short list of types
    ; that answer it from a real method rather than from a slot.
    lea rdi, [rel bko_contains_name]
    call bko_name_is
    test eax, eax
    jz .bko_try_getitem
    lea rdi, [rel bko_contains_methods]
    mov rsi, [rbp - BKO_TYPE]
    call bko_type_in_table
    test eax, eax
    jnz .bko_method
    jmp .bko_wrapper
.bko_try_getitem:
    lea rdi, [rel bko_getitem_name]
    call bko_name_is
    test eax, eax
    jz .bko_check_wrapper
    lea rdi, [rel bko_getitem_methods]
    mov rsi, [rbp - BKO_TYPE]
    call bko_type_in_table
    test eax, eax
    jnz .bko_method
    jmp .bko_wrapper

.bko_check_wrapper:
    lea rdi, [rel bko_wrapper_names]
    call bko_name_in_table
    test eax, eax
    jz .bko_method
    mov edx, eax
    jmp .bko_shaped
.bko_wrapper:
    mov edx, WRAP_ONE
.bko_shaped:
    mov eax, BUILTIN_KIND_WRAPPER
    pop rbx
    leave
    ret
.bko_method:
    mov eax, BUILTIN_KIND_METHOD
    pop rbx
    leave
    ret
END_FUNC builtin_kind_of

;; ============================================================================
;; method_descr_tp_descr_get(rdi = descr, rsi = obj_or_0, rdx = owner)
;;   -> rax = owned Value, or 0 on error
;; Fails: 0
;; ============================================================================
MDDG_SELF  equ 8
MDDG_OBJ   equ 16
MDDG_FRAME equ 16               ; + 0 pushes = 16, 16-aligned
global method_descr_tp_descr_get
DEF_FUNC method_descr_tp_descr_get, MDDG_FRAME
    test rsi, rsi
    jz .mddg_self
    mov [rbp - MDDG_SELF], rdi
    mov [rbp - MDDG_OBJ], rsi
    extern builtin_should_bind
    call builtin_should_bind
    ERR_M1 .mddg_fail
    mov rdi, [rbp - MDDG_SELF]
    mov rsi, [rbp - MDDG_OBJ]
    call method_new
    leave
    ret
.mddg_self:
    mov rax, rdi
    INCREF rax
    leave
    ret
.mddg_fail:
    RET_NULL
    leave
    ret
END_FUNC method_descr_tp_descr_get
