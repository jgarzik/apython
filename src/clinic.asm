; clinic.asm - argument binding for a builtin that CPython declares through
; Argument Clinic.
;
; A ClinicSpec (clinic.inc) says what the function takes; clinic_bind sorts
; the call into one slot per parameter and words every refusal as CPython's
; _PyArg_UnpackKeywords does.

%include "macros.inc"
%include "object.inc"
%include "clinic.inc"

extern str_data_cmp
extern exc_TypeError_type
extern exc_format

section .text

;; ============================================================================
;; clinic_bind(rdi = args without self, rsi = nargs, keyword values included,
;;             rdx = a ClinicSpec, rcx = one out slot per parameter) -> rax = 0
;; Fails: -1
;;
;; Consumes kw_names_pending.  A slot holds a borrowed Value, or 0 for a
;; parameter that was not given.
;; ============================================================================
CB_NKW   equ 8              ; keywords not yet matched to a parameter
CB_NARGS equ 16
CB_I     equ 24
CB_FRAME equ 40             ; + 5 pushes = 80, 16-aligned
DEF_FUNC clinic_bind, CB_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                ; args
    mov r13, rsi                ; the positional count, below
    mov rbx, rdx                ; the spec
    mov r14, rcx                ; out
    mov [rbp - CB_NARGS], rsi
    xor r15d, r15d
    xchg r15, [gs:ThreadState.kw_names_pending]
    xor eax, eax
    test r15, r15
    jz .have_nkw
    mov rax, [r15 + PyTupleObject.ob_size]
.have_nkw:
    mov [rbp - CB_NKW], rax
    sub r13, rax

    cmp rsi, [rbx + ClinicSpec.total]
    jg .too_many
    cmp r13, [rbx + ClinicSpec.maxpos]
    jg .too_many_positional
    mov rax, [rbx + ClinicSpec.posonly]
    cmp rax, [rbx + ClinicSpec.minpos]
    cmovg rax, [rbx + ClinicSpec.minpos]
    cmp r13, rax
    jl .too_few_positional

    xor ecx, ecx
.copy:
    xor eax, eax
    cmp rcx, r13
    jge .store
    mov rax, [r12 + rcx*8]
.store:
    mov [r14 + rcx*8], rax
    inc rcx
    cmp rcx, [rbx + ClinicSpec.total]
    jl .copy

    ; The rest by name, in the order of the parameters: the first required one
    ; that is missing is the one reported.
    mov rax, [rbx + ClinicSpec.posonly]
    cmp rax, r13
    cmovl rax, r13
    mov [rbp - CB_I], rax
.by_name:
    mov rdi, [rbp - CB_I]
    cmp rdi, [rbx + ClinicSpec.total]
    jge .names_done
    call cb_find
    mov rcx, [rbp - CB_I]
    test rax, rax
    jz .absent
    mov [r14 + rcx*8], rax
    dec qword [rbp - CB_NKW]
    jmp .next
.absent:
    cmp rcx, [rbx + ClinicSpec.minpos]
    jl .missing
    cmp rcx, [rbx + ClinicSpec.maxpos]
    jl .next
    cmp rcx, [rbx + ClinicSpec.required]
    jl .missing
.next:
    inc qword [rbp - CB_I]
    jmp .by_name

.names_done:
    cmp qword [rbp - CB_NKW], 0
    jg .leftover
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.leftover:
    ; A parameter given twice, or a name the function does not have.
    mov rax, [rbx + ClinicSpec.posonly]
    mov [rbp - CB_I], rax
.twice_loop:
    mov rdi, [rbp - CB_I]
    cmp rdi, r13
    jge .unexpected
    call cb_find
    test rax, rax
    jnz .twice
    inc qword [rbp - CB_I]
    jmp .twice_loop
.twice:
    mov rax, [rbp - CB_I]
    mov r8, rax
    sub r8, [rbx + ClinicSpec.posonly]
    mov rcx, [rbx + ClinicSpec.names + r8*8]
    lea r8, [rax + 1]
    mov rdx, [rbx + ClinicSpec.fname]
    CSTRING rsi, "argument for %s given by name ('%s') and position (%d)"
    jmp .raise
.unexpected:
    mov qword [rbp - CB_I], 0
.unexpected_loop:
    mov rax, [rbp - CB_I]
    mov rcx, [r15 + PyTupleObject.ob_item]
    mov rdi, [rcx + rax*8]
    call cb_known
    test eax, eax
    jz .unknown
    inc qword [rbp - CB_I]
    jmp .unexpected_loop
.unknown:
    mov rax, [rbp - CB_I]
    mov rcx, [r15 + PyTupleObject.ob_item]
    mov rdx, [rcx + rax*8]
    mov rcx, [rbx + ClinicSpec.forname]
    CSTRING rsi, "'%S' is an invalid keyword argument for %s"
    jmp .raise

.missing:
    mov rdx, [rbx + ClinicSpec.fname]
    mov r8, rcx
    sub r8, [rbx + ClinicSpec.posonly]
    lea r9, [rcx + 1]
    mov rcx, [rbx + ClinicSpec.names + r8*8]
    mov r8, r9
    CSTRING rsi, "%s missing required argument '%s' (pos %d)"
    jmp .raise

.too_many:
    mov rdx, [rbx + ClinicSpec.fname]
    mov rcx, [rbx + ClinicSpec.total]
    mov r8, rsi
    CSTRING r9, "s"
    cmp rcx, 1
    jne .many_plural
    CSTRING r9, ""
.many_plural:
    CSTRING rsi, "%s takes at most %d argument%s (%d given)"
    test r13, r13
    jnz .count_after
    CSTRING rsi, "%s takes at most %d keyword argument%s (%d given)"
.count_after:
    xchg r8, r9
    jmp .raise

.too_many_positional:
    mov rdx, [rbx + ClinicSpec.fname]
    mov rcx, [rbx + ClinicSpec.maxpos]
    test rcx, rcx
    jz .no_positional
    CSTRING rsi, "%s takes exactly %d positional argument%s (%d given)"
    cmp [rbx + ClinicSpec.minpos], rcx
    jge .positional_count
    CSTRING rsi, "%s takes at most %d positional argument%s (%d given)"
    jmp .positional_count
.no_positional:
    CSTRING rsi, "%s takes no positional arguments"
    jmp .raise
.too_few_positional:
    mov rdx, [rbx + ClinicSpec.fname]
    mov rcx, rax
    CSTRING rsi, "%s takes exactly %d positional argument%s (%d given)"
    cmp rcx, [rbx + ClinicSpec.maxpos]
    jge .positional_count
    CSTRING rsi, "%s takes at least %d positional argument%s (%d given)"
.positional_count:
    CSTRING r8, "s"
    cmp rcx, 1
    jne .positional_plural
    CSTRING r8, ""
.positional_plural:
    mov r9, r13
.raise:
    lea rdi, [rel exc_TypeError_type]
    call exc_format
    mov rax, -1
    jmp .out
END_FUNC clinic_bind

;; ============================================================================
;; clinic_check(rdi = args without self, rsi = nargs, keyword values included,
;;              rdx = a ClinicSpec of 32 parameters at most) -> rax = 0
;; Fails: -1
;;
;; clinic_bind for a function that goes on to bind them itself: kw_names_pending
;; is consumed only with an error.
;; ============================================================================
CCH_KW    equ 8
CCH_OUT   equ 16 + 32 * 8
CCH_FRAME equ CCH_OUT       ; + 0 pushes = 272, 16-aligned
DEF_FUNC clinic_check, CCH_FRAME
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - CCH_KW], rax
    lea rcx, [rbp - CCH_OUT]
    call clinic_bind
    ERR_M1 .out
    mov rcx, [rbp - CCH_KW]
    mov [gs:ThreadState.kw_names_pending], rcx
.out:
    leave
    ret
END_FUNC clinic_check

;; cb_find(rdi = a parameter's index; rbx, r12, r13, r15 as in clinic_bind)
;;   -> rax = the Value its name was given, or 0
CBF_NAME  equ 8
CBF_FRAME equ 8             ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL cb_find, CBF_FRAME
    push r14
    test r15, r15
    jz .none
    sub rdi, [rbx + ClinicSpec.posonly]
    js .none
    mov rax, [rbx + ClinicSpec.names + rdi*8]
    mov [rbp - CBF_NAME], rax
    xor r14d, r14d
.loop:
    cmp r14, [r15 + PyTupleObject.ob_size]
    jge .none
    mov rax, [r15 + PyTupleObject.ob_item]
    mov rdi, [rax + r14*8]
    lea rdi, [rdi + PyStrObject.data]
    mov rsi, [rbp - CBF_NAME]
    call str_data_cmp
    test eax, eax
    jz .found
    inc r14
    jmp .loop
.found:
    add r14, r13
    mov rax, [r12 + r14*8]
    pop r14
    leave
    ret
.none:
    xor eax, eax
    pop r14
    leave
    ret
END_FUNC cb_find

;; cb_known(rdi = a keyword str; rbx = the spec) -> eax = 1 if a parameter
;;   has that name, else 0
CBK_NAME  equ 8
CBK_FRAME equ 8             ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL cb_known, CBK_FRAME
    push r14
    lea rax, [rdi + PyStrObject.data]
    mov [rbp - CBK_NAME], rax
    mov r14, [rbx + ClinicSpec.total]
    sub r14, [rbx + ClinicSpec.posonly]
.loop:
    dec r14
    js .no
    mov rdi, [rbp - CBK_NAME]
    mov rsi, [rbx + ClinicSpec.names + r14*8]
    call str_data_cmp
    test eax, eax
    jnz .loop
    mov eax, 1
    pop r14
    leave
    ret
.no:
    xor eax, eax
    pop r14
    leave
    ret
END_FUNC cb_known
