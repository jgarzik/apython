; sub.asm - Pattern.sub and Pattern.subn.
;
; The pieces of the result are gathered in a list and joined once at the end,
; as CPython's pattern_subx has it.  A replacement of the wrong kind is
; therefore the join's error, and names its place among the pieces.

%include "macros.inc"
%include "object.inc"
%include "sre.inc"
%include "clinic.inc"

extern ap_memchr
extern bytes_like_ptr_len
extern bytes_method_join
extern exc_MemoryError_type
extern list_append
extern list_new
extern obj_decref
extern sre_args_sub
extern sre_empty
extern sre_match_new
extern sre_search
extern sre_state_fini
extern sre_state_init
extern sre_state_reset_marks
extern sre_string_len
extern sre_substr_from_state
extern sre_template_expand
extern sre_template_parse
extern str_method_join
extern str_type
extern tuple_new

section .rodata
CLINIC_SPEC sre_spec_sub, "sub", 0, 2, 3, 3, "repl", "string", "count"
CLINIC_SPEC sre_spec_subn, "subn", 0, 2, 3, 3, "repl", "string", "count"

section .text

;; sre_pattern_sub_method(rdi = args, rsi = nargs) -> rax = the new str or bytes
;; Pattern.sub(repl, string, count=0)
;; Fails: 0
DEF_FUNC_BARE sre_pattern_sub_method
    lea rdx, [rel sre_spec_sub]
    xor ecx, ecx
    jmp sre_subx
END_FUNC sre_pattern_sub_method

;; sre_pattern_subn_method(rdi = args, rsi = nargs) -> rax = (the new str or
;;   bytes, how many replacements)
;; Pattern.subn(repl, string, count=0)
;; Fails: 0
DEF_FUNC_BARE sre_pattern_subn_method
    lea rdx, [rel sre_spec_subn]
    mov ecx, 1
    jmp sre_subx
END_FUNC sre_pattern_subn_method

; What the filter is, in SBX_KIND.
SBX_LITERAL  equ 0              ; a str or a buffer that goes in as it is
SBX_TEMPLATE equ 1              ; a parsed template that names a group
SBX_CALLABLE equ 2

;; ============================================================================
;; sre_subx(rdi = args, rsi = nargs, rdx = a ClinicSpec, ecx = 1 for subn)
;;   -> rax = the result of sub or of subn
;; Fails: 0
;; ============================================================================
SBX_PAT     equ 8
SBX_REPL    equ 16
SBX_STR     equ 24
SBX_COUNT   equ 32
SBX_LIST    equ 40              ; the pieces, owned
SBX_FILTER  equ 48              ; what replaces a match, owned
SBX_KIND    equ 56
SBX_NSUBS   equ 64
SBX_LASTEND equ 72              ; where the match before this one ended
SBX_SUBN    equ 80
SBX_PIECE   equ 88              ; a piece on its way into the list
SBX_CALL    equ 104             ; two Values: an argument vector
SBX_STATE   equ 104 + SRE_State_size
SBX_FRAME   equ SBX_STATE       ; + 2 pushes
DEF_FUNC_LOCAL sre_subx, SBX_FRAME
    push r12
    push r13
    mov [rbp - SBX_SUBN], rcx
    mov rax, [rdi]
    mov [rbp - SBX_PAT], rax
    add rdi, ARG1
    dec rsi
    mov r8, rdx
    lea rdx, [rbp - SBX_STR]
    lea rcx, [rbp - SBX_COUNT]
    call sre_args_sub
    ERR_NULL .out
    mov [rbp - SBX_REPL], rax
    mov rdi, rax
    call .make_filter
    ERR_NULL .out
    mov [rbp - SBX_FILTER], rax

    lea rdi, [rbp - SBX_STATE]
    mov rsi, [rbp - SBX_PAT]
    mov rdx, [rbp - SBX_STR]
    xor ecx, ecx
    mov r8, 0x7fffffffffffffff
    TS_LEA r9, ts_sre_cpcache   ; per-thread SRE_CpCache
    call sre_state_init
    ERR_M1 .fail_filter
    xor edi, edi
    mov [rbp - SBX_NSUBS], rdi
    mov [rbp - SBX_LASTEND], rdi
    call list_new
    mov [rbp - SBX_LIST], rax
    test rax, rax
    jz .no_memory

.next:
    mov rax, [rbp - SBX_COUNT]
    test rax, rax
    jz .search                  ; 0 is no limit
    cmp [rbp - SBX_NSUBS], rax
    jge .tail
.search:
    lea rdi, [rbp - SBX_STATE]
    call sre_state_reset_marks
    call sre_search
    ERR_M1 .fail
    test eax, eax
    jz .tail
    mov r12, [rbp - SBX_STATE + SRE_State.str_start]
    mov r13, [rbp - SBX_STATE + SRE_State.str_pos]

    mov rsi, [rbp - SBX_LASTEND]
    cmp rsi, r12
    jge .replacement
    mov rdx, r12                ; what lies between two matches
    lea rdi, [rbp - SBX_STATE]
    call sre_substr_from_state
    call .append
    ERR_M1 .fail

.replacement:
    cmp qword [rbp - SBX_KIND], SBX_LITERAL
    jne .filter
    mov rdi, [rbp - SBX_LIST]
    mov rsi, [rbp - SBX_FILTER]
    call list_append
    ERR_M1 .fail
    jmp .replaced
.filter:
    lea rdi, [rbp - SBX_STATE]
    mov rsi, [rbp - SBX_PAT]
    mov rdx, [rbp - SBX_STR]
    call sre_match_new
    mov [rbp - SBX_CALL], rax
    test rax, rax
    jz .no_memory
    mov rdi, [rbp - SBX_FILTER]
    cmp qword [rbp - SBX_KIND], SBX_TEMPLATE
    jne .call
    mov rsi, rax
    call sre_template_expand    ; err: tested once the match is released
    jmp .filtered
.call:
    lea rsi, [rbp - SBX_CALL]
    mov edx, 1
    mov rax, [rdi + PyObject.ob_type]
    call [rax + PyTypeObject.tp_call]
.filtered:
    mov [rbp - SBX_PIECE], rax
    mov rdi, [rbp - SBX_CALL]
    call obj_decref
    mov rax, [rbp - SBX_PIECE]
    ERR_NULL .fail
    LOAD_NONE rcx
    cmp rax, rcx
    je .replaced                ; None is no replacement, and no piece
    call .append
    ERR_M1 .fail

.replaced:
    ; After an empty match the next search starts in the same place, and may
    ; not be empty.
    mov [rbp - SBX_LASTEND], r13
    inc qword [rbp - SBX_NSUBS]
    xor eax, eax
    cmp r13, r12
    sete al
    mov [rbp - SBX_STATE + SRE_State.must_advance], eax
    mov [rbp - SBX_STATE + SRE_State.str_pos], r13
    mov [rbp - SBX_STATE + SRE_State.str_start], r13
    jmp .next

.tail:
    lea rdi, [rbp - SBX_STATE]
    call sre_string_len
    mov rdx, rax
    mov rsi, [rbp - SBX_LASTEND]
    cmp rsi, rdx
    jge .join
    lea rdi, [rbp - SBX_STATE]
    call sre_substr_from_state
    call .append
    ERR_M1 .fail

.join:
    lea rdi, [rbp - SBX_STATE]
    call sre_state_fini
    mov rdi, [rbp - SBX_FILTER]
    DECREF_V rdi, rcx
    mov rax, [rbp - SBX_PAT]
    mov edx, [rax + SRE_PatternObject.is_bytes]
    mov r12d, edx
    call sre_empty
    mov [rbp - SBX_CALL], rax   ; the separator: "" or b""
    mov rcx, [rbp - SBX_LIST]
    cmp qword [rcx + PyListObject.ob_size], 0
    je .joined
    mov [rbp - SBX_CALL + 8], rcx
    lea rdi, [rbp - SBX_CALL]
    mov esi, 2
    test r12d, r12d
    jnz .join_bytes
    call str_method_join        ; err: tested once the pieces are released
    jmp .release_separator
.join_bytes:
    call bytes_method_join      ; err: likewise
.release_separator:
    mov [rbp - SBX_PIECE], rax
    mov rdi, [rbp - SBX_CALL]
    call obj_decref
    mov rax, [rbp - SBX_PIECE]
.joined:
    mov [rbp - SBX_PIECE], rax
    mov rdi, [rbp - SBX_LIST]
    call obj_decref
    mov rax, [rbp - SBX_PIECE]
    ERR_NULL .out
    cmp qword [rbp - SBX_SUBN], 0
    je .out
    mov edi, 2
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - SBX_PIECE]
    mov [rcx], rdx
    mov rdx, [rbp - SBX_NSUBS]
    V_PACK_I64 rdx, r9
    mov [rcx + 8], rdx
.out:
    pop r13
    pop r12
    leave
    ret

.no_memory:
    SET_EXC exc_MemoryError_type, "out of memory"
.fail:
    mov rdi, [rbp - SBX_LIST]
    test rdi, rdi
    jz .fail_state
    call obj_decref
.fail_state:
    lea rdi, [rbp - SBX_STATE]
    call sre_state_fini
.fail_filter:
    mov rdi, [rbp - SBX_FILTER]
    DECREF_V rdi, rcx
    RET_NULL
    pop r13
    pop r12
    leave
    ret

; rax = a piece, owned, or 0 for no memory -> rax = 0, or -1 and an exception
.append:
    sub rsp, 8
    mov [rbp - SBX_PIECE], rax
    test rax, rax
    jz .append_none
    mov rdi, [rbp - SBX_LIST]
    mov rsi, rax
    call list_append            ; err: -1 is this one's, after the release
    mov rdi, [rbp - SBX_PIECE]
    mov [rbp - SBX_PIECE], rax
    DECREF_V rdi, rcx
    mov rax, [rbp - SBX_PIECE]
    add rsp, 8
    ret
.append_none:
    SET_EXC exc_MemoryError_type, "out of memory"
    mov rax, -1
    add rsp, 8
    ret

; rdi = repl -> rax = the filter, owned, and SBX_KIND; 0 and an exception
.make_filter:
    sub rsp, 8
    V_TEST_PTR rdi, rcx
    ja .parse                   ; a number: the parser refuses it
    mov qword [rbp - SBX_KIND], SBX_CALLABLE
    mov rcx, [rdi + PyObject.ob_type]
    cmp qword [rcx + PyTypeObject.tp_call], 0
    jne .filter_is_repl
    ; Without a backslash it stands for itself.
    mov qword [rbp - SBX_KIND], SBX_LITERAL
    lea rax, [rdi + PyStrObject.data]
    mov r10, [rdi + PyStrObject.ob_size]
    IS_TYPE rcx, str_type
    je .scan
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .scan
    call bytes_like_ptr_len
    test ecx, ecx
    jz .parse
.scan:
    test r10, r10
    jz .filter_is_repl
    mov rdi, rax
    mov rsi, r10
    mov edx, `\\`
    call ap_memchr
    test rax, rax
    jz .filter_is_repl
.parse:
    mov rdi, [rbp - SBX_REPL]
    mov rsi, [rbp - SBX_PAT]
    call sre_template_parse
    ERR_NULL .filter_out
    mov qword [rbp - SBX_KIND], SBX_TEMPLATE
    cmp qword [rax + PyListObject.ob_size], 1
    ja .filter_out
    mov qword [rbp - SBX_KIND], SBX_LITERAL
    mov rcx, [rax + PyListObject.ob_item]
    mov rcx, [rcx]
    INCREF rcx
    mov [rbp - SBX_PIECE], rcx
    mov rdi, rax
    call obj_decref
    mov rax, [rbp - SBX_PIECE]
.filter_out:
    add rsp, 8
    ret
.filter_is_repl:
    mov rax, [rbp - SBX_REPL]
    INCREF_V rax, rcx
    add rsp, 8
    ret
END_FUNC sre_subx

%if (SBX_FRAME + 16) % 16
%error sre_subx: its frame is not 16-aligned
%endif
