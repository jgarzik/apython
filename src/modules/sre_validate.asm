; sre_validate.asm - the check a code list passes before it becomes a pattern.
;
; _sre.compile takes a list of numbers, and the engine follows the offsets in
; it without looking.  This is CPython's _validate: every word is in a place
; the compiler would put it, every jump lands where one may, and every group
; exists.

%include "macros.inc"
%include "object.inc"
%include "sre.inc"

section .rodata
; How an opcode is checked, by opcode.
SVK_BAD      equ 0              ; not one the compiler starts an item with
SVK_PLAIN    equ 1              ; no operand
SVK_ARG      equ 2              ; one, which may be anything
SVK_MARK     equ 3
SVK_AT       equ 4
SVK_IN       equ 5
SVK_INFO     equ 6
SVK_BRANCH   equ 7
SVK_ONE      equ 8              ; a repeat of a single item
SVK_REPEAT   equ 9
SVK_ATOMIC   equ 10
SVK_GROUPREF equ 11
SVK_EXISTS   equ 12
SVK_ASSERT   equ 13
SVK_JUMP     equ 14
sv_kinds:
    db SVK_PLAIN, SVK_PLAIN, SVK_PLAIN, SVK_PLAIN       ; FAILURE, SUCCESS, ANY, ANY_ALL
    db SVK_ASSERT, SVK_ASSERT, SVK_AT, SVK_BRANCH       ; ASSERT, ASSERT_NOT, AT, BRANCH
    db SVK_BAD, SVK_BAD, SVK_BAD, SVK_GROUPREF          ; CATEGORY, CHARSET, BIGCHARSET, GROUPREF
    db SVK_EXISTS, SVK_IN, SVK_INFO, SVK_JUMP           ; GROUPREF_EXISTS, IN, INFO, JUMP
    db SVK_ARG, SVK_MARK, SVK_BAD, SVK_BAD              ; LITERAL, MARK, MAX_UNTIL, MIN_UNTIL
    db SVK_ARG, SVK_BAD, SVK_BAD, SVK_REPEAT            ; NOT_LITERAL, NEGATE, RANGE, REPEAT
    db SVK_ONE, SVK_BAD, SVK_ONE, SVK_ATOMIC            ; REPEAT_ONE, SUBPATTERN, MIN_REPEAT_ONE, ATOMIC_GROUP
    db SVK_REPEAT, SVK_ONE                              ; the two POSSESSIVE repeats
    db SVK_GROUPREF, SVK_IN, SVK_ARG, SVK_ARG           ; the four of _IGNORE
    db SVK_GROUPREF, SVK_IN, SVK_ARG, SVK_ARG           ; of _LOC_IGNORE
    db SVK_GROUPREF, SVK_IN, SVK_ARG, SVK_ARG           ; of _UNI_IGNORE
    db SVK_BAD                                          ; RANGE_UNI_IGNORE

section .text

; Blocks nested deeper than this are refused rather than run out of stack.
SRE_NEST_MAX equ 20000

; SV_WORD -- eax = the word at rbx, which moves past it; to .bad at the end
%macro SV_WORD 0
    cmp rbx, r12
    jae .bad
    mov eax, [rbx]
    add rbx, 4
%endmacro

; SV_SKIP less -- r13 = the skip at rbx, which moves past it; to .bad when it
; leaves the block.  It counts from its own word, or from `less` before it.
%macro SV_SKIP 1
    cmp rbx, r12
    jae .bad
    mov r13d, [rbx]
    mov ecx, r13d
%if %1
    sub ecx, %1
    jc .bad
%endif
    mov rdx, r12
    sub rdx, rbx
    shr rdx, 2
    cmp rcx, rdx
    ja .bad
    add rbx, 4
%endmacro

;; ============================================================================
;; sre_validate(rdi = a pattern's code, rsi = its length in words, rdx = the
;;   number of groups) -> eax = 0 when the engine may run it, -1 when not
;; ============================================================================
DEF_FUNC sre_validate, 8        ; + 1 push = 16, 16-aligned
    push r14
    cmp rdx, SRE_MAXGROUPS
    ja .refuse                  ; a negative one too
    test rsi, rsi
    jz .refuse
    lea rsi, [rdi + rsi*4 - 4]
    cmp dword [rsi], SRE_OP_SUCCESS
    jne .refuse
    mov r14, rdx
    mov edx, SRE_NEST_MAX
    call sv_block
    neg eax                     ; a jump at the end is no good out here
    sbb eax, eax
    jmp .out
.refuse:
    mov eax, -1
.out:
    pop r14
    leave
    ret
END_FUNC sre_validate

;; ============================================================================
;; sv_block(rdi = code, rsi = its end, rdx = the depth left,
;;   r14 = groups) -> eax = 0 when it is well formed, 1 when it is and ends in
;;   a JUMP, -1 when it is not
;; ============================================================================
SVB_TARGET equ 8               ; where every arm of a branch jumps to
SVB_OP     equ 16
SVB_DEPTH  equ 24
SVB_FRAME  equ 24              ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL sv_block, SVB_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    dec rdx
    js .bad
    mov [rbp - SVB_DEPTH], rdx
    cmp rbx, r12
    ja .bad
.next:
    cmp rbx, r12
    jae .good
    mov eax, [rbx]
    add rbx, 4
    mov [rbp - SVB_OP], rax
    cmp eax, SRE_OP_COUNT
    jae .bad
    lea rcx, [rel sv_kinds]
    movzx ecx, byte [rcx + rax]
    cmp ecx, SVK_PLAIN
    jb .bad
    je .next
    cmp ecx, SVK_MARK
    jb .arg
    je .mark
    cmp ecx, SVK_IN
    jb .at
    je .in
    cmp ecx, SVK_BRANCH
    jb .info
    je .branch
    cmp ecx, SVK_REPEAT
    jbe .repeat
    cmp ecx, SVK_GROUPREF
    jb .atomic
    je .groupref
    cmp ecx, SVK_ASSERT
    jb .exists
    je .assert
    lea rax, [rbx + 4]          ; a JUMP and its skip come last
    cmp rax, r12
    jne .bad
    mov eax, 1
    jmp .out

.arg:
    SV_WORD
    jmp .next
.mark:
    SV_WORD                     ; two for each group, and two more as CPython
    shr eax, 1                  ; has it: sre_state_set_mark makes room
    cmp rax, r14
    ja .bad
    jmp .next
.at:
    SV_WORD
    cmp eax, SRE_AT_UNI_NON_BOUNDARY
    ja .bad
    jmp .next
.groupref:
    SV_WORD
    cmp rax, r14
    jae .bad
    jmp .next

.in:                            ; <skip> a set, FAILURE
    SV_SKIP 0
    cmp r13d, 2
    jb .bad
    mov rdi, rbx
    lea rsi, [rbx + r13*4 - 8]
    call sv_charset
    test eax, eax
    jnz .bad
    lea rbx, [rbx + r13*4 - 4]
    cmp dword [rbx - 4], SRE_OP_FAILURE
    jne .bad
    jmp .next

.info:                          ; <skip> <flags> <min> <max>, a prefix or a set
    SV_SKIP 0
    lea r13, [rbx + r13*4 - 4]  ; where it ends
    SV_WORD
    mov edx, eax
    SV_WORD
    SV_WORD
    cmp rbx, r13
    ja .bad
    cmp edx, SRE_INFO_PREFIX
    je .prefix
    cmp edx, SRE_INFO_PREFIX | SRE_INFO_LITERAL
    je .prefix
    cmp edx, SRE_INFO_CHARSET
    je .info_set
    test edx, edx
    jnz .bad
    cmp rbx, r13
    jne .bad
    jmp .next
.info_set:
    lea rsi, [r13 - 4]
    cmp rbx, rsi
    ja .bad
    cmp dword [rsi], SRE_OP_FAILURE
    jne .bad
    mov rdi, rbx
    mov rbx, r13
    call sv_charset
    test eax, eax
    jnz .bad
    jmp .next
.prefix:                        ; <length> <skip>, the prefix, its overlaps
    SV_WORD
    mov r8d, eax
    SV_WORD
    mov rcx, r13
    sub rcx, rbx
    js .bad
    shr rcx, 3
    cmp r8, rcx
    ja .bad
    lea rbx, [rbx + r8*4]
    mov rcx, r8
.overlap:
    test rcx, rcx
    jz .overlapped
    cmp [rbx], r8d
    jae .bad
    add rbx, 4
    dec rcx
    jmp .overlap
.overlapped:
    cmp rbx, r13
    jne .bad
    jmp .next

.branch:                        ; arms of <skip> code JUMP <skip>, then a 0
    mov qword [rbp - SVB_TARGET], 0
.arm:
    SV_SKIP 0
    test r13d, r13d
    jz .arms_done
    mov rdi, rbx
    lea rsi, [rbx + r13*4 - 12]
    mov rbx, rsi
    mov rdx, [rbp - SVB_DEPTH]
    call sv_block
    test eax, eax
    jnz .bad
    SV_WORD
    cmp eax, SRE_OP_JUMP
    jne .bad
    SV_SKIP 0
    lea rax, [rbx + r13*4 - 4]
    cmp qword [rbp - SVB_TARGET], 0
    jne .arm_target
    mov [rbp - SVB_TARGET], rax
.arm_target:
    cmp rax, [rbp - SVB_TARGET]
    jne .bad
    jmp .arm
.arms_done:
    cmp rbx, [rbp - SVB_TARGET]
    jne .bad
    jmp .next

.repeat:                        ; <skip> <min> <max> code, and how it ends
    SV_SKIP 0
    SV_WORD
    mov edx, eax
    SV_WORD                     ; MAXREPEAT is the largest there is
    cmp edx, eax
    ja .bad
    mov rdi, rbx
    lea rsi, [rbx + r13*4 - 12]
    lea rcx, [rel sv_kinds]
    mov rax, [rbp - SVB_OP]
    cmp byte [rcx + rax], SVK_ONE
    jne .repeat_body
    sub rsi, 4
.repeat_body:
    mov rbx, rsi
    mov rdx, [rbp - SVB_DEPTH]
    call sv_block
    test eax, eax
    jnz .bad
    SV_WORD
    cmp dword [rbp - SVB_OP], SRE_OP_REPEAT
    jne .want_success
    cmp eax, SRE_OP_MAX_UNTIL
    je .next
    cmp eax, SRE_OP_MIN_UNTIL
    jne .bad
    jmp .next

.atomic:                        ; <skip> code SUCCESS
    SV_SKIP 0
    mov rdi, rbx
    lea rsi, [rbx + r13*4 - 8]
    jmp .closed_body
.assert:                        ; <skip> <width behind> code SUCCESS
    SV_SKIP 0
    SV_WORD
    mov rdi, rbx
    lea rsi, [rbx + r13*4 - 12]
.closed_body:
    mov rbx, rsi
    mov rdx, [rbp - SVB_DEPTH]
    call sv_block
    test eax, eax
    jnz .bad
    SV_WORD
.want_success:
    cmp eax, SRE_OP_SUCCESS
    jne .bad
    jmp .next

.exists:                        ; <group> <skip> code, and JUMP <skip> code
    SV_WORD
    cmp rax, r14
    jae .bad
    SV_SKIP 1
    lea rsi, [rbx + r13*4 - 8]
    mov rdi, rbx
    mov rbx, rsi
    mov rdx, [rbp - SVB_DEPTH]
    call sv_block
    test eax, eax
    js .bad
    jz .next
    sub rbx, 4                  ; at the jump's skip: the other arm
    SV_SKIP 0
    lea rsi, [rbx + r13*4 - 4]
    mov rdi, rbx
    mov rbx, rsi
    mov rdx, [rbp - SVB_DEPTH]
    call sv_block
    test eax, eax
    jnz .bad
    jmp .next

.bad:
    mov eax, -1
    jmp .out
.good:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sv_block

;; sv_charset(rdi = a set's code, rsi = its end) -> eax = 0, or -1 when it is
;;   not well formed
;; ABI: leaf
DEF_FUNC_BARE_LOCAL sv_charset
.next:
    cmp rdi, rsi
    jae .good
    mov eax, [rdi]
    add rdi, 4
    mov rcx, rsi
    sub rcx, rdi
    shr rcx, 2                  ; the words after it
    mov edx, 1
    cmp eax, SRE_OP_NEGATE
    je .next
    cmp eax, SRE_OP_LITERAL
    je .skip
    cmp eax, SRE_OP_CATEGORY
    je .category
    inc edx
    cmp eax, SRE_OP_RANGE
    je .skip
    cmp eax, SRE_OP_RANGE_UNI_IGNORE
    je .skip
    mov edx, 8                  ; a bit for each of 256
    cmp eax, SRE_OP_CHARSET
    je .skip
    cmp eax, SRE_OP_BIGCHARSET
    jne .bad
    ; <blocks>, a byte for each of 256 naming one, and the blocks
    cmp rcx, 1 + 64
    jb .bad
    mov r8d, [rdi]
    xor eax, eax
.block_index:
    movzx r9d, byte [rdi + 4 + rax]
    cmp r9d, r8d
    jae .bad
    inc eax
    cmp eax, 256
    jb .block_index
    lea rdx, [r8*8 + 1 + 64]
    jmp .skip
.category:
    test rcx, rcx
    jz .bad
    cmp dword [rdi], SRE_CATEGORY_UNI_NOT_LINEBREAK
    ja .bad
.skip:
    cmp rdx, rcx
    ja .bad
    lea rdi, [rdi + rdx*4]
    jmp .next
.good:
    xor eax, eax
    ret
.bad:
    mov eax, -1
    ret
END_FUNC sv_charset
