; builtins_exec.asm - exec()'s one keyword argument, closure=
;
; exec(source, globals=None, locals=None, /, *, closure=None).  globals and
; locals are positional-only; closure is keyword-only and supplies the cells a
; code object's free variables read.  A builtin receives its keyword values
; AFTER its positionals, named by ThreadState.kw_names_pending, and has to
; consume that itself: exec never looked, so `closure=f.__closure__` arrived
; as the locals mapping and the frame ran with a tuple of cells for f_locals.
;
; The checks are CPython 3.12's builtin_exec_impl, message for message.  The
; cells themselves reach the frame through ev_run_code, which gives it a
; function carrying them for COPY_FREE_VARS to read.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"

extern set_exception
extern set_type_error_with_name
extern rbt_append_cstr
extern ap_strcmp
extern exc_TypeError_type
extern exc_KeyError_type
extern exc_NameError_type
extern exc_isinstance
extern dict_type
extern dict_get
extern obj_decref
extern str_from_cstr_heap
extern code_type
extern tuple_type
extern cell_type
extern none_singleton

section .text

;; ============================================================================
;; exec_take_closure(rdi = args, rsi = nargs) -> rax = the positional count,
;;   rdx = the closure tuple (borrowed from args) or 0 for none
;; Fails: -1
;;
;; Consumes kw_names_pending.  Any keyword but closure is "'x' is an invalid
;; keyword argument for exec()"; closure=None is no closure.  With a code
;; object for source the closure must be exactly as long as its free
;; variables and hold only cells -- and a code object WITH free variables
;; requires one -- while a code object without them, or a str/bytes source,
;; refuses one.  Fewer than one positional is left for the caller's arity
;; check to report.
;; ============================================================================
XC_ARGS   equ 8
XC_NPOS   equ 16
XC_CLOS   equ 24
XC_KW     equ 32
XC_I      equ 40
XC_BUF    equ 176               ; 128-byte message buffer, rbp-176 .. rbp-48
XC_FRAME  equ 184               ; + 3 pushes = 208, 16-aligned
global exec_take_closure
DEF_FUNC exec_take_closure, XC_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - XC_ARGS], rdi
    mov [rbp - XC_NPOS], rsi
    mov qword [rbp - XC_CLOS], 0

    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .xc_have_kw
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - XC_KW], rax
    mov rcx, [rax + PyTupleObject.ob_size]
    sub [rbp - XC_NPOS], rcx
    mov qword [rbp - XC_I], 0
.xc_kw_loop:
    mov rax, [rbp - XC_KW]
    mov rcx, [rbp - XC_I]
    cmp rcx, [rax + PyTupleObject.ob_size]
    jae .xc_have_kw
    mov rax, [rax + PyTupleObject.ob_item]
    mov rbx, [rax + rcx*8]              ; the name, a str
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "closure"
    call ap_strcmp
    test eax, eax
    jnz .xc_bad_kw
    mov rax, [rbp - XC_NPOS]
    add rax, [rbp - XC_I]
    mov rcx, [rbp - XC_ARGS]
    mov rax, [rcx + rax*8]
    mov [rbp - XC_CLOS], rax
    inc qword [rbp - XC_I]
    jmp .xc_kw_loop

.xc_have_kw:
    mov rax, [rbp - XC_CLOS]
    IS_NONE rax, rcx
    jne .xc_not_none
    mov qword [rbp - XC_CLOS], 0
.xc_not_none:
    cmp qword [rbp - XC_NPOS], 1
    jb .xc_ok                           ; the caller reports the arity

    mov rax, [rbp - XC_ARGS]
    mov rbx, [rax]                      ; source
    V_TEST_PTR rbx, rcx
    ja .xc_not_code
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel code_type]
    cmp rax, rcx
    jne .xc_not_code

    ; The free variables: the CO_FAST_FREE entries of co_localspluskinds.
    xor r12d, r12d
    mov rax, [rbx + PyCodeObject.co_localspluskinds]
    test rax, rax
    jz .xc_counted
    mov rcx, [rax + PyBytesObject.ob_size]
    lea rdx, [rax + PyBytesObject.data]
    xor r8d, r8d
.xc_count:
    cmp r8, rcx
    jae .xc_counted
    test byte [rdx + r8], CO_FAST_FREE
    jz .xc_count_next
    inc r12
.xc_count_next:
    inc r8
    jmp .xc_count
.xc_counted:
    mov r13, [rbp - XC_CLOS]
    test r12, r12
    jnz .xc_needs_closure
    test r13, r13
    jz .xc_ok
    FAIL exc_TypeError_type, "cannot use a closure with this code object", .xc_fail

.xc_needs_closure:
    test r13, r13
    jz .xc_bad_len
    V_TEST_PTR r13, rcx
    ja .xc_bad_len
    mov rax, [r13 + PyObject.ob_type]
    lea rcx, [rel tuple_type]
    cmp rax, rcx
    jne .xc_bad_len                     ; exactly a tuple, as CPython checks
    cmp r12, [r13 + PyTupleObject.ob_size]
    jne .xc_bad_len
    mov rdx, [r13 + PyTupleObject.ob_item]
    xor r8d, r8d
.xc_cells:
    cmp r8, r12
    jae .xc_ok
    mov rax, [rdx + r8*8]
    V_TEST_PTR rax, rcx
    ja .xc_bad_len
    mov rax, [rax + PyObject.ob_type]
    lea rcx, [rel cell_type]
    cmp rax, rcx
    jne .xc_bad_len
    inc r8
    jmp .xc_cells

.xc_not_code:
    cmp qword [rbp - XC_CLOS], 0
    je .xc_ok
    FAIL exc_TypeError_type, "closure can only be used when source is a code object", .xc_fail

.xc_ok:
    mov rax, [rbp - XC_NPOS]
    mov rdx, [rbp - XC_CLOS]
    pop r13
    pop r12
    pop rbx
    leave
    ret

.xc_bad_len:
    ; "code object requires a closure of exactly length N"; r12 = N.
    lea rdi, [rbp - XC_BUF]
    CSTRING rsi, "code object requires a closure of exactly length "
    call rbt_append_cstr
    mov rdi, rax                        ; the NUL it wrote
    ; N's digits, most significant first, through a scratch run at the
    ; buffer's tail.
    lea rsi, [rbp - XC_BUF + 127]
    mov byte [rsi], 0
    mov rax, r12
    mov ecx, 10
.xc_digit:
    xor edx, edx
    div rcx
    add dl, '0'
    dec rsi
    mov [rsi], dl
    test rax, rax
    jnz .xc_digit
    call rbt_append_cstr
    jmp .xc_raise

.xc_bad_kw:
    ; rbx = the name: "'x' is an invalid keyword argument for exec()".
    lea rdi, [rbp - XC_BUF]
    CSTRING rsi, "'"
    call rbt_append_cstr
    mov rdi, rax
    lea rsi, [rbx + PyStrObject.data]
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "' is an invalid keyword argument for exec()"
    call rbt_append_cstr
.xc_raise:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - XC_BUF]
    call set_exception
.xc_fail:
    mov rax, -1
    xor edx, edx
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC exec_take_closure

;; ============================================================================
;; ns_mapping_get(rdi = mapping Value, rsi = name PyStrObject*)
;;   -> rax = owned Value, or 0 (KeyError absorbed; other exceptions pending)
;; Fails: 0?
;; ============================================================================
NMG_MAP   equ 8
NMG_KEY   equ 16
NMG_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
global ns_mapping_get
DEF_FUNC ns_mapping_get, NMG_FRAME
    test rdi, rdi
    jz .nmg_miss
    V_TEST_PTR rdi, rax
    ja .nmg_not_sub
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    je .nmg_exact_dict
    mov rcx, [rax + PyTypeObject.tp_as_mapping]
    test rcx, rcx
    jz .nmg_not_sub
    mov rcx, [rcx + PyMappingMethods.mp_subscript]
    test rcx, rcx
    jz .nmg_not_sub
    call rcx                    ; mp_subscript(mapping, key) -> owned Value or 0
    test rax, rax
    jnz .nmg_ret
    ; Absorb KeyError; propagate any other exception.
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .nmg_miss
    lea rsi, [rel exc_KeyError_type]
    call exc_isinstance         ; err: static exception type
    test eax, eax
    jz .nmg_miss
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.nmg_miss:
    xor eax, eax
.nmg_ret:
    leave
    ret
.nmg_exact_dict:
    call dict_get               ; err: 0 with optional pending exception propagated
    leave
    ret
.nmg_not_sub:
    mov rsi, rdi
    CSTRING rdi, `'\x01' object is not subscriptable`
    call set_type_error_with_name
    xor eax, eax
    leave
    ret
END_FUNC ns_mapping_get

;; ============================================================================
;; ns_load_global_fallback(rdi = PyFrame*, rsi = name PyStrObject*)
;;   -> rax = owned Value, or 0 (exception pending, or NameError not yet raised)
;; Fails: 0?
;; ============================================================================
NLGF_FRAME_P equ 8
NLGF_NAME    equ 16
NLGF_FRAME   equ 16             ; + 0 pushes = 16, 16-aligned
global ns_load_global_fallback
DEF_FUNC ns_load_global_fallback, NLGF_FRAME
    mov [rbp - NLGF_FRAME_P], rdi
    mov [rbp - NLGF_NAME], rsi
    mov rdi, [rdi + PyFrame.globals]
    call ns_mapping_get         ; err: tested below
    test rax, rax
    jnz .nlgf_ret
    cmp qword [gs:ThreadState.current_exception], 0
    jne .nlgf_fail
    mov rdi, [rbp - NLGF_FRAME_P]
    mov rdi, [rdi + PyFrame.builtins]
    mov rsi, [rbp - NLGF_NAME]
    call ns_mapping_get         ; err: 0 or pending exception returned to caller
    leave
    ret
.nlgf_fail:
    xor eax, eax
.nlgf_ret:
    leave
    ret
END_FUNC ns_load_global_fallback

section .data
lbc_key_cache: dq 0
section .text

;; ============================================================================
;; load_build_class_lookup(rdi = builtins Value) -> rax = owned Value or 0
;; Looks up "__build_class__" in frame->builtins, raising NameError if absent.
;; Fails: 0
;; ============================================================================
LBC_BLT   equ 8
LBC_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
global load_build_class_lookup
DEF_FUNC load_build_class_lookup, LBC_FRAME
    mov [rbp - LBC_BLT], rdi
    mov rsi, [rel lbc_key_cache]
    test rsi, rsi
    jnz .lbc_have_key
    CSTRING rdi, "__build_class__"
    call str_from_cstr_heap
    mov [rel lbc_key_cache], rax
    mov rsi, rax
.lbc_have_key:
    mov rdi, [rbp - LBC_BLT]
    call ns_mapping_get         ; err: tested below
    test rax, rax
    jnz .lbc_ret
    cmp qword [gs:ThreadState.current_exception], 0
    jne .lbc_fail
    SET_EXC exc_NameError_type, "__build_class__ not found"
.lbc_fail:
    xor eax, eax
.lbc_ret:
    leave
    ret
END_FUNC load_build_class_lookup

ASM_INIT
