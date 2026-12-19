; sre_module.asm - _sre built-in module for apython
; Provides _sre.compile() and SRE constants needed by the re module.

%include "macros.inc"
extern val_to_i64
%include "object.inc"
%include "sre.inc"

extern ap_malloc
extern ap_free
extern obj_decref
extern str_from_cstr_heap
extern dict_new
extern dict_set
extern module_new
extern builtin_func_new
extern exc_OverflowError_type
extern exc_TypeError_type

; From sre_pattern.asm
extern sre_pattern_type

;; ============================================================================
;; sre_compile_func(PyObject **args, int64_t nargs) -> (rax, edx)
;; _sre.compile(pattern, flags, code, groups, groupindex, indexgroup)
;;
;; args is a Value array (8-byte stride):
;;   args[0] = pattern (str)
;;   args[1] = flags (int)
;;   args[2] = code (list of ints)
;;   args[3] = groups (int)
;;   args[4] = groupindex (dict)
;;   args[5] = indexgroup (tuple)
;; ============================================================================
SC_ARGS     equ 8
SC_NARGS    equ 16
SC_PATTERN  equ 24
SC_FLAGS    equ 32
SC_CODE     equ 40
SC_GROUPS   equ 48
SC_GINDEX   equ 56
SC_IGROUP   equ 64
SC_CODEBUF  equ 72
SC_CODELEN  equ 80
SC_ISBYTES  equ 88            ; is the pattern a buffer, not a str?
SC_S1     equ 96            ; spill slots, by nesting depth
SC_FRAME  equ 104           ; 88 + 8 slots + 8 pad, + 5 pushes = 144, 16-aligned

DEF_FUNC_LOCAL sre_compile_func, SC_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov [rbp - SC_ARGS], rdi
    mov [rbp - SC_NARGS], rsi

    ; Exactly six.  "At least six" let a longer call through.
    cmp rsi, 6
    jb .compile_error_args
    ja .compile_too_many

    ; Extract args (one Value per slot)
    ; args[0] = pattern string
    mov rax, [rdi]
    mov [rbp - SC_PATTERN], rax

    ; args[2] = code (list of ints)
    mov rax, [rdi + ARG2]
    mov [rbp - SC_CODE], rax

    ; args[1] = flags, args[3] = groups — both ints, immediate or boxed
    mov rdi, [rdi + ARG1]
    call val_to_i64
    mov [rbp - SC_FLAGS], rax
    mov rdi, [rbp - SC_ARGS]
    mov rdi, [rdi + ARG3]
    call val_to_i64
    mov [rbp - SC_GROUPS], rax
    mov rdi, [rbp - SC_ARGS]

    ; args[4] = groupindex (dict or None)
    mov rax, [rdi + ARG4]
    IS_NONE rax
    jne .have_groupindex
    xor eax, eax               ; NULL for None
.have_groupindex:
    mov [rbp - SC_GINDEX], rax

    ; args[5] = indexgroup (tuple or None)
    mov rax, [rdi + ARG5]
    IS_NONE rax
    jne .have_indexgroup
    xor eax, eax
.have_indexgroup:
    mov [rbp - SC_IGROUP], rax

    ; Every one of these is read as the object it should be from here on, so
    ; each is checked first; an int or a float is not an object at all.
    ; The pattern is looked at last, as CPython does.
    mov rax, [rbp - SC_CODE]
    V_TEST_PTR rax, rcx
    ja .bad_code
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_LIST_SUBCLASS
    jnz .code_is_list
    extern list_type
    lea rdx, [rel list_type]
    cmp rcx, rdx
    jne .bad_code
.code_is_list:
    mov rax, [rbp - SC_GINDEX]
    test rax, rax
    jz .gindex_ok               ; None
    V_TEST_PTR rax, rcx
    ja .bad_groupindex
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jnz .gindex_ok
    extern dict_type
    lea rdx, [rel dict_type]
    cmp rcx, rdx
    jne .bad_groupindex
.gindex_ok:
    mov rax, [rbp - SC_IGROUP]
    test rax, rax
    jz .igroup_ok               ; None
    V_TEST_PTR rax, rcx
    ja .bad_indexgroup
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_TUPLE_SUBCLASS
    jnz .igroup_ok
    extern tuple_type
    lea rdx, [rel tuple_type]
    cmp rcx, rdx
    jne .bad_indexgroup
.igroup_ok:
    ; The pattern: None, a str, or anything with a buffer.
    mov rdi, [rbp - SC_PATTERN]
    V_TEST_PTR rdi, rcx
    ja .bad_pattern
    mov qword [rbp - SC_ISBYTES], 0
    LOAD_NONE rcx
    cmp rdi, rcx
    je .pattern_ok
    extern str_type
    mov rcx, [rdi + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .pattern_ok
    IS_TYPE rcx, str_type
    je .pattern_ok
    mov qword [rbp - SC_ISBYTES], 1
    extern bytes_like_ptr_len
    call bytes_like_ptr_len
    test ecx, ecx
    jnz .pattern_ok
    mov rdi, [rbp - SC_PATTERN]
    extern PyObject_CheckBuffer
    call PyObject_CheckBuffer
    test eax, eax
    jz .bad_pattern
.pattern_ok:

    ; Convert code list to u32 array
    ; Get list size
    mov r12, [rbp - SC_CODE]   ; code list
    mov r13, [r12 + PyListObject.ob_size]  ; code length
    mov [rbp - SC_CODELEN], r13

    ; Allocate u32 array
    lea rdi, [r13*4]
    call ap_malloc
    mov r14, rax               ; r14 = u32* code buffer
    mov [rbp - SC_CODEBUF], r14

    ; Iterate the code list, taking the low 32 bits of each integer.
    ;
    ; Extract the full integer value, not just immediate tags: compiled
    ; patterns carry MAXREPEAT (4294967295) which can be GMP-backed, and
    ; _NamedIntConstant is an int subclass (int_unwrap flattens compact forms
    ; but leaves GMP-backed ints as pointers).
    mov r15, [r12 + PyListObject.ob_item]       ; payloads
    xor ecx, ecx               ; index
.code_loop:
    cmp rcx, r13
    jge .code_done
    extern int_unwrap
    mov rdi, [r15 + rcx*8]
    mov [rbp - SC_S1], rcx
    call int_unwrap            ; bool, a compact heap int and an int subclass
                               ; all flatten to INT_KIND_I64 here
    cmp edx, INT_KIND_I64
    je .code_check_range
    cmp edx, INT_KIND_GMP
    jne .code_type_error_pop
    extern int_fits_i64
    push rdi
    sub rsp, 8
    call int_fits_i64
    add rsp, 8
    pop rdi
    test eax, eax
    jz .code_overflow
    extern int_to_i64
    call int_to_i64
    mov rdi, rax
.code_check_range:
    mov rax, 0xFFFFFFFF
    cmp rdi, rax
    ja .code_overflow
    mov rcx, [rbp - SC_S1]
    mov eax, edi
    mov [r14 + rcx*4], eax     ; the low 32 bits, as the engine reads them
    inc rcx
    jmp .code_loop

.code_overflow:
    mov rdi, r14               ; free code buffer
    call ap_free
    lea rdi, [rel exc_OverflowError_type]
    lea rsi, [rel sm_code_overflow_err]
    extern set_exception
    call set_exception
    jmp .compile_fail

.code_type_error_pop:
    mov rcx, [rbp - SC_S1]
.code_type_error:
    ; Non-int element in code list — raise TypeError
    mov rdi, r14               ; free code buffer
    call ap_free
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel sm_code_type_err]
    call set_exception
    jmp .compile_fail
.code_done:

    ; Allocate SRE_PatternObject
    mov edi, SRE_PatternObject_size
    call ap_malloc
    mov rbx, rax               ; rbx = pattern object

    ; Initialize
    INIT_OBJ_RC rbx
    lea rax, [rel sre_pattern_type]
    mov [rbx + PyObject.ob_type], rax

    ; Set fields
    mov rax, [rbp - SC_PATTERN]
    mov [rbx + SRE_PatternObject.pattern], rax
    INCREF rax  ; INCREF pattern string

    mov rax, [rbp - SC_FLAGS]
    mov [rbx + SRE_PatternObject.flags], eax

    mov rax, [rbp - SC_GROUPS]
    mov [rbx + SRE_PatternObject.groups], eax

    mov rax, [rbp - SC_GINDEX]
    mov [rbx + SRE_PatternObject.groupindex], rax
    test rax, rax
    jz .no_gi_incref
    INCREF rax
.no_gi_incref:

    mov rax, [rbp - SC_IGROUP]
    mov [rbx + SRE_PatternObject.indexgroup], rax
    test rax, rax
    jz .no_ig_incref
    INCREF rax
.no_ig_incref:

    mov [rbx + SRE_PatternObject.code], r14
    mov [rbx + SRE_PatternObject.code_len], r13

    ; A pattern compiled from BYTES matches bytes-like subjects and answers
    ; bytes.  The engine is the same either way -- bytes are byte-indexed,
    ; which is the ASCII path it already has -- so all this records is which
    ; kind was asked for.
    mov rax, [rbp - SC_ISBYTES]
    mov [rbx + SRE_PatternObject.is_bytes], rax

    ; Return pattern object
    mov rax, rbx

    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.bad_pattern:
    CSTRING rdi, `expected string or bytes-like object, got '\x01'`
    mov rsi, [rbp - SC_PATTERN]
    jmp .bad_argument
.bad_code:
    CSTRING rdi, `compile() argument 'code' must be list, not \x01`
    mov rsi, [rbp - SC_CODE]
    jmp .bad_argument
.bad_groupindex:
    CSTRING rdi, `compile() argument 'groupindex' must be dict, not \x01`
    mov rsi, [rbp - SC_GINDEX]
    jmp .bad_argument
.bad_indexgroup:
    CSTRING rdi, `compile() argument 'indexgroup' must be tuple, not \x01`
    mov rsi, [rbp - SC_IGROUP]
.bad_argument:
    extern set_type_error_with_name
    call set_type_error_with_name   ; rax = 0
    jmp .compile_fail

.compile_error_args:
    FAIL exc_TypeError_type, "_sre.compile() requires 6 arguments", .compile_fail

.compile_too_many:
    ; Nothing is held yet, so this one returns: the count is in the message,
    ; as CPython's is.
    CSTRING rdi, "compile() takes at most 6 arguments ("
    mov rsi, [rbp - SC_NARGS]
    CSTRING rdx, " given)"
    extern set_type_error_counted
    call set_type_error_counted ; rax = 0
.compile_fail:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sre_compile_func

;; ============================================================================
;; sre_ascii_iscased_func(PyObject **args, int64_t nargs) -> (rax, edx)
;; ============================================================================
DEF_FUNC_LOCAL sre_ascii_iscased_func
    cmp rsi, 1
    jne .aic_error
    mov rax, [rdi]              ; char value (SmallInt payload)
    ; A-Z or a-z?
    cmp eax, 'A'
    jb .aic_false
    cmp eax, 'Z'
    jbe .aic_true
    cmp eax, 'a'
    jb .aic_false
    cmp eax, 'z'
    jbe .aic_true
.aic_false:
    xor eax, eax
    RET_BOOL_RAX
    leave
    ret
.aic_true:
    mov eax, 1
    RET_BOOL_RAX
    leave
    ret
.aic_error:
    SET_EXC exc_TypeError_type, "ascii_iscased() takes 1 argument"
    leave
    ret
END_FUNC sre_ascii_iscased_func

;; ============================================================================
;; sre_ascii_tolower_func(PyObject **args, int64_t nargs) -> (rax, edx)
;; ============================================================================
DEF_FUNC_LOCAL sre_ascii_tolower_func
    cmp rsi, 1
    jne .atl_error
    mov rdi, [rdi]
    call val_to_i64
    cmp eax, 'A'
    jb .atl_done
    cmp eax, 'Z'
    ja .atl_done
    add eax, 32
.atl_done:
    V_PACK_I64 rax, rdx
    leave
    ret
.atl_error:
    SET_EXC exc_TypeError_type, "ascii_tolower() takes 1 argument"
    leave
    ret
END_FUNC sre_ascii_tolower_func

;; ============================================================================
;; sre_unicode_iscased_func(PyObject **args, int64_t nargs) -> (rax, edx)
;; True iff chr(ch) != chr(ch).lower() or chr(ch) != chr(ch).upper().
;; ============================================================================
DEF_FUNC_LOCAL sre_unicode_iscased_func
    cmp rsi, 1
    jne .uic_error
    mov rdi, [rdi]
    call val_to_i64
    cmp rax, 128
    jae .uic_uni
    cmp eax, 'A'
    jb .uic_false
    cmp eax, 'Z'
    jbe .uic_true
    cmp eax, 'a'
    jb .uic_false
    cmp eax, 'z'
    jbe .uic_true
.uic_false:
    xor eax, eax
    RET_BOOL_RAX
    leave
    ret
.uic_uni:
    mov edi, eax
    extern ucase_find
    call ucase_find
    test rax, rax
    jz .uic_false
    cmp dword [rax + 24], -1    ; UC_EXP != -1 => multi-char case mapping
    jne .uic_true
    cmp dword [rax + 8], 0      ; UC_UPPER delta != 0
    jne .uic_true
    cmp dword [rax + 12], 0     ; UC_LOWER delta != 0
    je .uic_false
.uic_true:
    mov eax, 1
    RET_BOOL_RAX
    leave
    ret
.uic_error:
    SET_EXC exc_TypeError_type, "unicode_iscased() takes 1 argument"
    leave
    ret
END_FUNC sre_unicode_iscased_func

;; ============================================================================
;; sre_unicode_tolower_func(PyObject **args, int64_t nargs) -> (rax, edx)
;; ============================================================================
DEF_FUNC_LOCAL sre_unicode_tolower_func
    cmp rsi, 1
    jne .utl_error
    mov rdi, [rdi]
    call val_to_i64
    mov edi, eax
    extern sre_unicode_tolower
    call sre_unicode_tolower
    V_PACK_I64 rax, rdx
    leave
    ret
.utl_error:
    SET_EXC exc_TypeError_type, "unicode_tolower() takes 1 argument"
    leave
    ret
END_FUNC sre_unicode_tolower_func

;; ============================================================================
;; sre_getlower_func(PyObject **args, int64_t nargs) -> (rax, edx)
;; _sre.getlower(char, flags) — same as tolower with flag check
;; ============================================================================
SGF_S1    equ 8             ; spill slots, by nesting depth
SGF_FRAME equ 16            ; 0 + 8 slots + 8 pad, + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL sre_getlower_func, SGF_FRAME
    cmp rsi, 2
    jne .gl_error
    mov [rbp - SGF_S1], rdi
    mov rdi, [rdi]             ; args[0] = char
    call val_to_i64
    mov rdi, [rbp - SGF_S1]
    mov [rbp - SGF_S1], rax
    mov rdi, [rdi + ARG1]         ; args[1] = flags
    call val_to_i64
    mov ecx, eax
    mov rax, [rbp - SGF_S1] ; char
    ; If ASCII flag, use ASCII tolower
    test ecx, SRE_FLAG_ASCII
    jnz .gl_ascii
    mov edi, eax
    call sre_unicode_tolower
    jmp .gl_done
.gl_ascii:
    cmp eax, 'A'
    jb .gl_done
    cmp eax, 'Z'
    ja .gl_done
    add eax, 32
.gl_done:
    V_PACK_I64 rax, rdx
    leave
    ret
.gl_error:
    SET_EXC exc_TypeError_type, "getlower() takes 2 arguments"
    leave
    ret
END_FUNC sre_getlower_func

;; ============================================================================
;; sre_template_func(PyObject **args, int64_t nargs) -> (rax, edx)
;; _sre.template(pattern, template) -> template (validated passthrough)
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
    extern int_is_integer
    call int_is_integer
    test eax, eax
    jz .tmpl_need_int
    mov rax, [rbx + PyListObject.ob_item]
    mov rdi, [rax + r13*8]
    extern obj_as_index
    call obj_as_index           ; err: checked via current_exception (-1 valid!)
    cmp qword [gs:ThreadState.current_exception], 0
    jne .tmpl_fail
    test rax, rax
    js .tmpl_invalid
    add r13, 2
    jmp .tmpl_loop
.tmpl_ok:
    mov rax, rbx
    INCREF_V rax, rdx
    pop r13
    pop r12
    pop rbx
    leave
    ret
.tmpl_error:
    SET_EXC exc_TypeError_type, "template() takes exactly 2 arguments"
    jmp .tmpl_fail
.tmpl_not_list:
    SET_EXC exc_TypeError_type, "template() argument 2 must be list"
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
    MODULE_ADD_FUNC sre_compile_func,        sm_compile_name
    MODULE_ADD_FUNC sre_ascii_iscased_func,  sm_ascii_iscased
    MODULE_ADD_FUNC sre_ascii_tolower_func,  sm_ascii_tolower
    MODULE_ADD_FUNC sre_unicode_iscased_func, sm_unicode_iscased
    MODULE_ADD_FUNC sre_unicode_tolower_func, sm_unicode_tolower
    MODULE_ADD_FUNC sre_getlower_func,       sm_getlower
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
sm_getlower:        db "getlower", 0
sm_getcodesize:     db "getcodesize", 0

sm_template:        db "template", 0
sm_MAGIC:           db "MAGIC", 0
sm_CODESIZE:        db "CODESIZE", 0
sm_MAXREPEAT:       db "MAXREPEAT", 0
sm_MAXGROUPS:       db "MAXGROUPS", 0
sm_copyright:       db "copyright", 0
sm_copyright_val:   db "_sre for apython", 0
sm_code_type_err:     db "expected int in code list", 0
sm_code_overflow_err: db "Python int too large to convert to C unsigned int", 0
