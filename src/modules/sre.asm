; sre_module.asm - _sre built-in module for apython
; Provides _sre.compile() and SRE constants needed by the re module.

%include "macros.inc"
%include "object.inc"
%include "statictype.inc"
%include "sre.inc"
%include "clinic.inc"

extern PyBuffer_Release
extern PyObject_GetBuffer
extern ap_malloc
extern ap_free
extern bytes_type
extern clinic_bind
extern dict_type
extern exc_MemoryError_type
extern exc_RuntimeError_type
extern int_is_integer
extern int_view
extern list_type
extern obj_as_clinic_int
extern type_type
extern obj_as_index
extern obj_decref
extern set_type_error_with_name
extern sre_not_string
extern sre_validate
extern str_type
extern tuple_type
extern str_from_cstr_heap
extern dict_new
extern dict_set
extern module_new
extern builtin_func_new
extern builtin_func_new_checked
extern exc_OverflowError_type
extern exc_format
extern exc_TypeError_type

; From sre_pattern.asm
extern sre_pattern_type

;; sc_code_word(rdi = a Value) -> rax = it as a word of code
;; Fails: -1
SCW_VAL   equ 8
SCW_LIMB  equ 16
SCW_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL sc_code_word, SCW_FRAME
    mov [rbp - SCW_VAL], rdi
    call int_is_integer
    test eax, eax
    jz .not_int
    mov rdi, [rbp - SCW_VAL]
    lea r8, [rbp - SCW_LIMB]
    call int_view               ; rax = the limbs, rdx = how many, signed
    test rdx, rdx
    js .negative
    jz .zero
    cmp rdx, 1
    jg .too_large
    mov rax, [rax]
    mov rcx, rax
    shr rcx, 32
    jnz .over_limit
    leave
    ret
.zero:
    xor eax, eax
    leave
    ret
.not_int:
    FAIL exc_TypeError_type, "an integer is required", .fail
.negative:
    FAIL exc_OverflowError_type, "can't convert negative value to unsigned int", .fail
.too_large:
    FAIL exc_OverflowError_type, "Python int too large to convert to C unsigned long", .fail
.over_limit:
    SET_EXC exc_OverflowError_type, "regular expression code size limit exceeded"
.fail:
    mov rax, -1
    leave
    ret
END_FUNC sc_code_word

; SC_WANT slot, flag, type, name, "type" -- a TypeError when the argument in
; the slot is not one of these
%macro SC_WANT 5
    mov r8, [rbp - SC_OUT + 8*%1]
    CSTRING rdx, %4
    CSTRING rcx, %5
    V_TEST_PTR r8, rax
    ja .bad_argument
    mov rax, [r8 + PyObject.ob_type]
    IS_TYPE rax, %3
    je %%ok
    test qword [rax + PyTypeObject.tp_flags], %2
    jz .bad_argument
%%ok:
%endmacro

section .rodata
CLINIC_SPEC sc_spec, "compile", 0, 6, 6, 6, "pattern", "flags", "code", "groups", "groupindex", "indexgroup"
section .text

;; ============================================================================
;; sre_compile_func(rdi = args, rsi = nargs) -> rax = a Pattern
;; Fails: 0
;; _sre.compile(pattern, flags, code, groups, groupindex, indexgroup)
;; ============================================================================
SCO_PATTERN equ 0               ; the arguments, as slots of SC_OUT
SCO_FLAGS   equ 1
SCO_CODE    equ 2
SCO_GROUPS  equ 3
SCO_GINDEX  equ 4
SCO_IGROUP  equ 5
SC_OUT      equ 48              ; six Values, ascending
SC_FLAGS    equ 56
SC_GROUPS   equ 64
SC_ISBYTES  equ 72              ; is the pattern a buffer, not a str?
SC_VIEW     equ 72 + Py_buffer_size
SC_FRAME    equ SC_VIEW         ; 168 + 3 pushes = 192, 16-aligned
DEF_FUNC_LOCAL sre_compile_func, SC_FRAME
    push rbx
    push r12
    push r13
    xor ebx, ebx                ; the code, once there is some
    lea rdx, [rel sc_spec]
    lea rcx, [rbp - SC_OUT]
    call clinic_bind
    ERR_M1 .fail
    lea rdi, [rbp - SC_OUT + 8*SCO_FLAGS]
    mov rdi, [rdi]
    call obj_as_clinic_int      ; err: rdx tells -1 from a failure
    test edx, edx
    jnz .fail
    mov [rbp - SC_FLAGS], rax
    SC_WANT SCO_CODE, TYPE_FLAG_LIST_SUBCLASS, list_type, 'code', 'list'
    mov rdi, [rbp - SC_OUT + 8*SCO_GROUPS]
    call obj_as_index
    ERR_M1 .fail
    mov [rbp - SC_GROUPS], rax
    SC_WANT SCO_GINDEX, TYPE_FLAG_DICT_SUBCLASS, dict_type, 'groupindex', 'dict'
    SC_WANT SCO_IGROUP, TYPE_FLAG_TUPLE_SUBCLASS, tuple_type, 'indexgroup', 'tuple'

    mov r12, [rbp - SC_OUT + 8*SCO_CODE]
    mov r12, [r12 + PyListObject.ob_size]
    lea rdi, [r12*4 + 4]
    call ap_malloc
    test rax, rax
    jz .no_memory
    mov rbx, rax
    xor r13d, r13d
.word:
    cmp r13, r12
    jae .words_done
    mov rcx, [rbp - SC_OUT + 8*SCO_CODE]
    mov rcx, [rcx + PyListObject.ob_item]
    mov rdi, [rcx + r13*8]
    call sc_code_word
    ERR_M1 .fail
    mov [rbx + r13*4], eax
    inc r13
    jmp .word
.words_done:

    ; The pattern: None, a str, or anything with a buffer.
    mov rdi, [rbp - SC_OUT + 8*SCO_PATTERN]
    xor r13d, r13d
    LOAD_NONE rcx
    cmp rdi, rcx
    je .have_kind
    V_TEST_PTR rdi, rcx
    ja .bad_pattern
    mov rcx, [rdi + PyObject.ob_type]
    IS_TYPE rcx, str_type
    je .have_kind
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .have_kind
    inc r13d
    IS_TYPE rcx, bytes_type
    je .have_kind
    lea rsi, [rbp - SC_VIEW]
    xor edx, edx                ; PyBUF_SIMPLE
    call PyObject_GetBuffer     ; err: negative, below
    test eax, eax
    js .bad_pattern
    lea rdi, [rbp - SC_VIEW]
    call PyBuffer_Release
.have_kind:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SC_GROUPS]
    call sre_validate
    test eax, eax
    jnz .invalid

    mov edi, SRE_PatternObject_size
    call ap_malloc
    test rax, rax
    jz .no_memory
    INIT_OBJ_RC rax
    lea rcx, [rel sre_pattern_type]
    mov [rax + PyObject.ob_type], rcx
    mov rcx, [rbp - SC_OUT + 8*SCO_PATTERN]
    INCREF rcx
    mov [rax + SRE_PatternObject.pattern], rcx
    mov rcx, [rbp - SC_FLAGS]
    mov [rax + SRE_PatternObject.flags], ecx
    mov rcx, [rbp - SC_GROUPS]
    mov [rax + SRE_PatternObject.groups], ecx
    mov rcx, [rbp - SC_OUT + 8*SCO_GINDEX]
    INCREF rcx
    mov [rax + SRE_PatternObject.groupindex], rcx
    mov rcx, [rbp - SC_OUT + 8*SCO_IGROUP]
    INCREF rcx
    mov [rax + SRE_PatternObject.indexgroup], rcx
    mov [rax + SRE_PatternObject.code], rbx
    mov [rax + SRE_PatternObject.code_len], r12
    ; The engine is the same for both kinds -- bytes are indexed by the byte,
    ; which is the path ASCII takes -- so this is only which was asked for.
    mov [rax + SRE_PatternObject.is_bytes], r13
    pop r13
    pop r12
    pop rbx
    leave
    ret

.bad_pattern:
    mov rdi, [rbp - SC_OUT + 8*SCO_PATTERN]
    call sre_not_string
    jmp .fail
.bad_argument:                  ; rdx = its name, rcx = what it must be, r8 = it
    lea rsi, [rel sm_bad_argument]
    LOAD_NONE rax
    cmp r8, rax
    jne .raise_argument
    lea rsi, [rel sm_none_argument]
.raise_argument:
    lea rdi, [rel exc_TypeError_type]
    call exc_format
    jmp .fail
.invalid:
    FAIL exc_RuntimeError_type, "invalid SRE code", .fail
.no_memory:
    SET_EXC exc_MemoryError_type, "out of memory"
.fail:
    test rbx, rbx
    jz .fail_out
    mov rdi, rbx
    call ap_free
.fail_out:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sre_compile_func

;; sre_ascii_tolower_func(rdi = args, rsi = nargs) -> rax = an int
;; Fails: 0
DEF_FUNC_LOCAL sre_ascii_tolower_func
    mov rdi, [rdi]
    call obj_as_clinic_int      ; err: rdx tells -1 from a failure
    test edx, edx
    jnz .fail
    lea ecx, [rax - 'A']
    cmp ecx, 'Z' - 'A'
    ja .have
    add eax, 32
.have:
    V_PACK_I64 rax, rdx
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC sre_ascii_tolower_func

;; sre_unicode_tolower_func(rdi = args, rsi = nargs) -> rax = an int
;; Fails: 0
DEF_FUNC_LOCAL sre_unicode_tolower_func
    mov rdi, [rdi]
    call obj_as_clinic_int      ; err: rdx tells -1 from a failure
    test edx, edx
    jnz .fail
    mov edi, eax
    extern sre_unicode_tolower
    call sre_unicode_tolower
    cdqe
    V_PACK_I64 rax, rdx
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC sre_unicode_tolower_func

;; sre_ascii_iscased_func(rdi = args, rsi = nargs) -> rax = True for a letter
;; Fails: 0
DEF_FUNC_LOCAL sre_ascii_iscased_func
    mov rdi, [rdi]
    call obj_as_clinic_int      ; err: rdx tells -1 from a failure
    test edx, edx
    jnz .fail
    or eax, 0x20
    sub eax, 'a'
    cmp eax, 'z' - 'a'
    setbe al
    movzx eax, al
    RET_BOOL_RAX
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC sre_ascii_iscased_func

;; sre_unicode_iscased_func(rdi = args, rsi = nargs) -> rax = True for a
;;   character that upper() or lower() changes
;; Fails: 0
DEF_FUNC_LOCAL sre_unicode_iscased_func
    mov rdi, [rdi]
    call obj_as_clinic_int      ; err: rdx tells -1 from a failure
    test edx, edx
    jnz .fail
    cmp eax, 128
    jae .unicode
    or eax, 0x20
    sub eax, 'a'
    cmp eax, 'z' - 'a'
    setbe al
    movzx eax, al
    jmp .have
.unicode:
    mov edi, eax
    extern ucase_find
    call ucase_find
    test rax, rax
    jz .have
    mov rcx, rax
    mov eax, 1
    cmp dword [rcx + 24], -1    ; UC_EXP: a mapping to several characters
    jne .have
    cmp dword [rcx + 8], 0      ; UC_UPPER's delta
    jne .have
    cmp dword [rcx + 12], 0     ; UC_LOWER's
    jne .have
    xor eax, eax
.have:
    RET_BOOL_RAX
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC sre_unicode_iscased_func

;; ============================================================================
;; sre_template_func(PyObject **args, int64_t nargs) -> (rax, edx)
;; _sre.template(pattern, template) -> an SRE_Template
;; It holds nothing: re.sub and Match.expand parse templates on their own, so
;; nothing reads one.
;; Validates that template is an odd-length list whose odd-indexed entries are
;; non-negative integers, matching CPython's _sre.template() error checks.
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL sre_template_func, 8     ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    cmp rsi, 2
    jne .tmpl_error
    mov rbx, [rdi + ARG1]          ; args[1] = template
    V_TEST_PTR rbx, rax
    ja .tmpl_not_list
    lea rcx, [rel list_type]
    mov rdi, [rbx + PyObject.ob_type]
    cmp rdi, rcx
    je .tmpl_is_list
    mov rsi, rcx
    extern type_is_subtype
    call type_is_subtype
    test eax, eax
    jz .tmpl_not_list
.tmpl_is_list:
    mov r12, [rbx + PyListObject.ob_size]
    cmp r12, 1
    jl .tmpl_invalid
    test r12, 1
    jz .tmpl_invalid
    mov r13d, 1                 ; odd indices: 1, 3, ..., n-2
.tmpl_loop:
    cmp r13, r12
    jge .tmpl_ok
    mov rax, [rbx + PyListObject.ob_item]
    mov rdi, [rax + r13*8]
    call int_is_integer
    test eax, eax
    jz .tmpl_need_int
    mov rax, [rbx + PyListObject.ob_item]
    mov rdi, [rax + r13*8]
    call obj_as_index
    ERR_M1 .tmpl_fail
    test rax, rax
    js .tmpl_invalid
    add r13, 2
    jmp .tmpl_loop
.tmpl_ok:
    mov edi, PyObject_size
    call ap_malloc
    INIT_OBJ_RC rax
    lea rcx, [rel sre_template_type]
    mov [rax + PyObject.ob_type], rcx
    pop r13
    pop r12
    pop rbx
    leave
    ret
.tmpl_error:
    mov rdx, rsi
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel sm_template_args]
    call exc_format
    jmp .tmpl_fail
.tmpl_not_list:
    mov rsi, rbx
    CSTRING rdi, `template() argument 2 must be list, not \x01`
    call set_type_error_with_name
    jmp .tmpl_fail
.tmpl_need_int:
    SET_EXC exc_TypeError_type, "an integer is required"
    jmp .tmpl_fail
.tmpl_invalid:
    SET_EXC exc_TypeError_type, "invalid template"
.tmpl_fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sre_template_func

;; ============================================================================
;; sre_getcodesize_func(PyObject **args, int64_t nargs) -> (rax, edx)
;; _sre.getcodesize() -> 4
;; ============================================================================
DEF_FUNC_LOCAL sre_getcodesize_func
    mov eax, SRE_CODESIZE
    V_PACK_I64 rax, rdx
    leave
    ret
END_FUNC sre_getcodesize_func

;; ============================================================================
;; Helper macros for adding entries to module dict
;; r12 = dict, preserved across calls
;; ============================================================================

; SRE_ADD_FUNC func_impl, name_cstr
; Add a builtin function to the module dict

; SRE_ADD_INT name_cstr, value
; Add a SmallInt constant to the module dict
%macro SRE_ADD_INT 2
    lea rdi, [rel %1]
    call str_from_cstr_heap
    mov [rbp - SMC_S1], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, %2
    V_PACK_I64 rdx, rcx      ; dict_set takes Values
    call dict_set
    mov rdi, [rbp - SMC_S1]
    call obj_decref
%endmacro

; SRE_ADD_STR key_cstr, val_cstr
; Add a string constant to the module dict
%macro SRE_ADD_STR 2
    lea rdi, [rel %1]
    call str_from_cstr_heap
    mov [rbp - SMC_S1], rax
    lea rdi, [rel %2]
    call str_from_cstr_heap
    mov rdx, rax
    mov rdi, r12
    mov rsi, [rbp - SMC_S1]
    mov [rbp - SMC_S1], rdx
    mov [rbp - SMC_S2], rsi
    call dict_set
    mov rdi, [rbp - SMC_S2]
    call obj_decref
    mov rdi, [rbp - SMC_S1]
    call obj_decref
%endmacro

;; ============================================================================
;; sre_module_create() -> PyObject*
;; Creates and returns the _sre module with all functions and constants.
;; ============================================================================
SMC_S1    equ 16            ; S1/S2: key and value strings in flight
SMC_S2    equ 24
SMC_FRAME equ 24            ; 8 + 16 slots, + 3 pushes = 48, 16-aligned

DEF_FUNC sre_module_create, SMC_FRAME
    push rbx
    push r12
    push r13

    ; Create module dict
    call dict_new
    mov r12, rax               ; r12 = module dict

    ; Functions
    MODULE_ADD_FUNC_KW sre_compile_func,     sm_compile_name
    MODULE_ADD_FUNC_N sre_ascii_iscased_func, sm_ascii_iscased, 1, 1
    MODULE_ADD_FUNC_N sre_ascii_tolower_func, sm_ascii_tolower, 1, 1
    MODULE_ADD_FUNC_N sre_unicode_iscased_func, sm_unicode_iscased, 1, 1
    MODULE_ADD_FUNC_N sre_unicode_tolower_func, sm_unicode_tolower, 1, 1
    MODULE_ADD_FUNC sre_getcodesize_func,    sm_getcodesize
    MODULE_ADD_FUNC sre_template_func,       sm_template

    ; Integer constants
    SRE_ADD_INT sm_MAGIC,     SRE_MAGIC
    SRE_ADD_INT sm_CODESIZE,  SRE_CODESIZE
    SRE_ADD_INT sm_MAXREPEAT, SRE_MAXREPEAT
    SRE_ADD_INT sm_MAXGROUPS, SRE_MAXGROUPS

    ; String constants
    SRE_ADD_STR sm_copyright, sm_copyright_val

    ; Create module object
    lea rdi, [rel sm_sre_name]
    call str_from_cstr_heap
    mov [rbp - SMC_S1], rax ; save name for DECREF
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov r13, rax                ; save module
    mov rdi, [rbp - SMC_S1] ; name string
    call obj_decref
    ; DECREF the dict — module_new INCREF'd it, so our original ref is extra
    mov rdi, r12
    call obj_decref
    mov rax, r13                ; restore module

    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sre_module_create

;; ============================================================================
;; Data
;; ============================================================================
section .rodata

sm_sre_name:        db "_sre", 0
sm_compile_name:    db "compile", 0
sm_ascii_iscased:   db "ascii_iscased", 0
sm_ascii_tolower:   db "ascii_tolower", 0
sm_unicode_iscased: db "unicode_iscased", 0
sm_unicode_tolower: db "unicode_tolower", 0
sm_getcodesize:     db "getcodesize", 0

sm_template:        db "template", 0
sm_bad_argument:    db "compile() argument '%s' must be %s, not %T", 0
sm_none_argument:   db "compile() argument '%s' must be %s, not None", 0
sm_template_args:   db "template expected 2 arguments, got %d", 0
sm_MAGIC:           db "MAGIC", 0
sm_CODESIZE:        db "CODESIZE", 0
sm_MAXREPEAT:       db "MAXREPEAT", 0
sm_MAXGROUPS:       db "MAXGROUPS", 0
sm_copyright:       db "copyright", 0
sm_copyright_val:   db "_sre for apython", 0

section .data
TYPE_BEGIN sre_template_type, sm_template_type, PyObject_size
    TYPE_SLOT tp_dealloc, ap_free
    TYPE_SLOT tp_flags, TYPE_FLAG_FINAL
TYPE_END

section .rodata
sm_template_type: db "_sre.SRE_Template", 0
