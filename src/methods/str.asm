; methods/str.asm - str: case, strip, search, replace, join, split, format
;
; Methods are registered into each type's tp_dict by methods_init, in
; methods_init.asm.  A method is name(PyObject *self, PyObject **args,
; int64_t nargs); args are borrowed, the result is a new reference.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"


; External functions
extern str_new
extern str_char_table
extern mem_fits
extern str_alloc_bytes
extern str_cp_width
extern ap_malloc
extern ap_free
extern ap_realloc
extern ap_memcpy
extern obj_decref
extern obj_repr
extern obj_str
extern str_from_cstr_heap
extern str_new_heap
extern list_new
extern obj_as_index
extern list_type
extern tuple_type
extern bool_true
extern set_exception
extern set_type_error_with_name
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_IndexError_type
extern exc_KeyError_type
extern str_type

; Set entry layout constants (must match set.asm)

; --- moved to a sibling file by the split ---
extern list_method_insert

section .text

;; ############################################################################
;;                         STRING METHODS
;; ############################################################################

;; ============================================================================
;; str_method_upper(args, nargs) -> new uppercase string
;; args[0] = self (PyStrObject*)
;; ============================================================================
DEF_FUNC str_method_upper
    ; The whole of it is str_case_map in methods/str_case.asm: the six differ
    ; only in which of the four Unicode mappings each character takes.
    mov rax, [rdi]
    mov rdi, rax
    xor esi, esi
    extern str_case_map
    call str_case_map           ; err: its 0 is this method's own
    leave
    ret
END_FUNC str_method_upper

;; ============================================================================
;; str_method_lower(args, nargs) -> new lowercase string
;; ============================================================================
DEF_FUNC str_method_lower
    ; The whole of it is str_case_map in methods/str_case.asm: the six differ
    ; only in which of the four Unicode mappings each character takes.
    mov rax, [rdi]
    mov rdi, rax
    mov esi, 1
    call str_case_map           ; err: its 0 is this method's own
    leave
    ret
END_FUNC str_method_lower

;; ============================================================================
section .rodata
;; One byte per possible byte value: 1 when it is ASCII whitespace as
;; str.split() and str.strip() define it (tab, LF, VT, FF, CR, space, and the
;; four ASCII separators \x1c-\x1f), 0 otherwise.  Wider Unicode spaces
;; (e.g. U+0085, U+00A0) are multi-byte in UTF-8 and handled separately.
global str_ws_class
str_ws_class:
    db 0,0,0,0,0,0,0,0,0,1,1,1,1,1,0,0
    db 0,0,0,0,0,0,0,0,0,0,0,0,1,1,1,1
    db 1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
section .text

;; ============================================================================
;; strip_char_matches(dil = byte, rsi = chars data or 0, rdx = chars len)
;;   -> eax = 1 when the byte should be stripped
;;
;; With no chars argument the set is whitespace, as before.  The argument was
;; accepted and then ignored outright, so "xxaxx".strip("x") returned the
;; string unchanged.
;; ============================================================================
DEF_FUNC_BARE_LOCAL strip_char_matches
    test rsi, rsi
    jz .scm_whitespace
    xor ecx, ecx
.scm_loop:
    cmp rcx, rdx
    jge .scm_no
    cmp dil, [rsi + rcx]
    je .scm_yes
    inc rcx
    jmp .scm_loop

.scm_whitespace:
    lea rcx, [rel str_ws_class]
    movzx eax, dil
    movzx eax, byte [rcx + rax]
    ret
.scm_no:
    xor eax, eax
    ret
.scm_yes:
    mov eax, 1
    ret
END_FUNC strip_char_matches

section .rodata
ssi_name_strip:  db "strip", 0
ssi_name_lstrip: db "lstrip", 0
ssi_name_rstrip: db "rstrip", 0
ssi_arg_msg:     db " arg must be None or str", 0
section .text

;; ============================================================================
;; str_ws_at(rdi = data, rsi = byte offset) -> eax = 1 when the character
;;   there is whitespace, ecx = its width in bytes
;;
;; The scan primitive split() needs.  ASCII is one compare and one table load,
;; which is what the byte loops this replaces cost; anything wider decodes and
;; asks uflags_of, which is the only thing that knows about U+00A0 and the
;; U+2000 block.
;; ============================================================================
DEF_FUNC_LOCAL str_ws_at
    movzx eax, byte [rdi + rsi]
    cmp al, 0x80
    jae .swa_wide
    lea rcx, [rel str_ws_class]
    movzx eax, byte [rcx + rax]
    mov ecx, 1
    leave
    ret
.swa_wide:
    extern ucase_utf8_get
    call ucase_utf8_get         ; eax = code point, ecx = width
    push rcx
    sub rsp, 8
    mov edi, eax
    extern uflags_of
    call uflags_of
    add rsp, 8
    pop rcx
    and eax, 16                 ; UF_SPACE; see str_cp_matches
    shr eax, 4
    leave
    ret
END_FUNC str_ws_at

;; ============================================================================
;; str_ws_before(rdi = data, rsi = the offset just PAST a character)
;;   -> eax = 1 when that character is whitespace, rcx = where it starts
;;
;; The same question asked backwards, which rsplit() and rstrip() need and
;; which a byte loop answered by subtracting one.  A character is found by
;; stepping back over its continuation bytes.
;; ============================================================================
SWB_DATA equ 8
SWB_END  equ 16
SWB_POS  equ 24
SWB_FRAME equ 32            ; + 0 pushes = 32
DEF_FUNC_LOCAL str_ws_before, SWB_FRAME
    mov [rbp - SWB_DATA], rdi
    mov [rbp - SWB_END], rsi
    mov rcx, rsi
.swb_back:
    dec rcx
    test rcx, rcx
    jle .swb_have
    mov al, [rdi + rcx]
    and al, 0xC0
    cmp al, 0x80
    je .swb_back
.swb_have:
    mov [rbp - SWB_POS], rcx
    mov rdi, [rbp - SWB_DATA]
    mov rsi, rcx
    call str_ws_at
    mov rcx, [rbp - SWB_POS]
    leave
    ret
END_FUNC str_ws_before

;; ============================================================================
;; str_cp_matches(edi = a code point, rsi = chars data or 0, rdx = chars byte
;;   length) -> eax = 1 when the character should be stripped
;;
;; The code-point twin of strip_char_matches, and the reason there has to be
;; one.  A byte table cannot answer for whitespace: U+00A0, U+2028 and U+3000
;; are two and three bytes in UTF-8, so no entry in a 256-byte array can name
;; them.  uflags_of can, and its UF_SPACE bit is exactly CPython's set --
;; gen_unicodecase.py generated it from str.isspace(), which is why
;; "\xa0".isspace() was already True while "a\xa0b".split() was not.
;;
;; With an explicit `chars` the comparison is by CODE POINT as well, and that
;; was not a refinement: comparing bytes made "\xe9\xe8x".strip("\xe8") strip
;; the 0xC3 lead byte the two characters share, and hand back a string that
;; is not valid UTF-8.
;; ============================================================================
SCM_CP    equ 8
SCM_CHARS equ 16
SCM_CLEN  equ 24
SCM_POS   equ 32
SCM_FRAME equ 48            ; + 0 pushes = 48
DEF_FUNC_LOCAL str_cp_matches, SCM_FRAME
    mov [rbp - SCM_CP], rdi
    mov [rbp - SCM_CHARS], rsi
    mov [rbp - SCM_CLEN], rdx
    test rsi, rsi
    jz .scpm_space

    mov qword [rbp - SCM_POS], 0
.scpm_loop:
    mov rsi, [rbp - SCM_POS]
    cmp rsi, [rbp - SCM_CLEN]
    jge .scpm_no
    mov rdi, [rbp - SCM_CHARS]
    call ucase_utf8_get         ; eax = code point, ecx = width
    movsxd rcx, ecx
    add [rbp - SCM_POS], rcx
    cmp eax, [rbp - SCM_CP]
    jne .scpm_loop
    mov eax, 1
    leave
    ret

.scpm_space:
    ; ASCII is the overwhelming majority and the byte table answers it in one
    ; load; only a wider character needs the flag tables.
    mov eax, [rbp - SCM_CP]
    cmp eax, 128
    jae .scpm_wide
    lea rcx, [rel str_ws_class]
    movzx eax, byte [rcx + rax]
    leave
    ret
.scpm_wide:
    mov edi, eax
    call uflags_of
    ; UF_SPACE, the fifth bit of the flag word gen_unicodecase.py builds.
    ; Named here rather than included: str_case.asm owns the enum and nothing
    ; else in this file needs it.
    and eax, 16
    shr eax, 4                  ; answer 0 or 1
    leave
    ret

.scpm_no:
    xor eax, eax
    leave
    ret
END_FUNC str_cp_matches

;; ============================================================================
;; str_strip_impl(rdi = args, rsi = nargs, edx = mode) -> Value
;; mode: bit 0 = strip the left, bit 1 = strip the right.
;; Fails: 0
;; ============================================================================
SSI_CHARS equ 8
SSI_CLEN  equ 16
SSI_MODE  equ 24
SSI_W     equ 32            ; a character's width, or where it starts
SSI_FRAME equ 32            ; + 4 pushes = 64, 16-aligned

DEF_FUNC_LOCAL str_strip_impl, SSI_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov [rbp - SSI_MODE], rdx
    mov qword [rbp - SSI_CHARS], 0
    mov qword [rbp - SSI_CLEN], 0

    mov rbx, [rdi]              ; self
    mov r12, [rbx + PyStrObject.ob_size]

    cmp rsi, 2
    jl .ssi_have_chars
    mov rax, [rdi + ARG1]          ; the chars argument
    ; None is the DEFAULT, not a refusal: `" a ".strip(None)` is " a ".strip()
    ; in CPython and was a TypeError here.
    IS_NONE rax
    je .ssi_have_chars
    V_TEST_PTR rax, rcx
    ja .ssi_type_error
    mov rcx, [rax + PyObject.ob_type]
    REQUIRE_STR_TYPE rcx, rdx, .ssi_type_error
    lea rcx, [rax + PyStrObject.data]
    mov [rbp - SSI_CHARS], rcx
    mov rcx, [rax + PyStrObject.ob_size]
    mov [rbp - SSI_CLEN], rcx

.ssi_have_chars:
    xor r13d, r13d              ; start
    mov r14, r12                ; end, exclusive

    ; Pure ASCII takes the byte loops below: every character is one byte, and
    ; a `chars` holding wider ones cannot match a byte under 0x80, so the
    ; comparison stays honest.  Anything else decodes.
    cmp r12, [rbx + PyStrObject.ob_length]
    jne .ssi_wide

    cmp qword [rbp - SSI_CHARS], 0
    jne .ssi_ascii_chars

    ; Fast path: ASCII whitespace strip via str_ws_class table, no per-byte call.
    lea rsi, [rel str_ws_class]
    lea rcx, [rbx + PyStrObject.data]
    test qword [rbp - SSI_MODE], 1
    jz .ssi_ws_right
.ssi_ws_left:
    cmp r13, r14
    jge .ssi_make
    movzx eax, byte [rcx + r13]
    cmp byte [rsi + rax], 0
    je .ssi_ws_right
    inc r13
    jmp .ssi_ws_left
.ssi_ws_right:
    test qword [rbp - SSI_MODE], 2
    jz .ssi_make
.ssi_ws_rloop:
    cmp r14, r13
    jle .ssi_make
    movzx eax, byte [rcx + r14 - 1]
    cmp byte [rsi + rax], 0
    je .ssi_make
    dec r14
    jmp .ssi_ws_rloop

.ssi_ascii_chars:
    test qword [rbp - SSI_MODE], 1
    jz .ssi_right
.ssi_left_loop:
    cmp r13, r14
    jge .ssi_make
    movzx edi, byte [rbx + PyStrObject.data + r13]
    mov rsi, [rbp - SSI_CHARS]
    mov rdx, [rbp - SSI_CLEN]
    call strip_char_matches
    test eax, eax
    jz .ssi_right
    inc r13
    jmp .ssi_left_loop

.ssi_right:
    test qword [rbp - SSI_MODE], 2
    jz .ssi_make
.ssi_right_loop:
    cmp r14, r13
    jle .ssi_make
    movzx edi, byte [rbx + PyStrObject.data + r14 - 1]
    mov rsi, [rbp - SSI_CHARS]
    mov rdx, [rbp - SSI_CLEN]
    call strip_char_matches
    test eax, eax
    jz .ssi_make
    dec r14
    jmp .ssi_right_loop

; --- the same two scans, one code point at a time ------------------------
.ssi_wide:
    test qword [rbp - SSI_MODE], 1
    jz .ssi_wide_right
.ssi_wide_left:
    cmp r13, r14
    jge .ssi_wide_right_check
    lea rdi, [rbx + PyStrObject.data]
    mov rsi, r13
    call ucase_utf8_get         ; eax = code point, ecx = width
    movsxd rcx, ecx
    mov [rbp - SSI_W], rcx
    mov edi, eax
    mov rsi, [rbp - SSI_CHARS]
    mov rdx, [rbp - SSI_CLEN]
    call str_cp_matches
    test eax, eax
    jz .ssi_wide_right_check
    add r13, [rbp - SSI_W]
    jmp .ssi_wide_left

.ssi_wide_right_check:
.ssi_wide_right:
    test qword [rbp - SSI_MODE], 2
    jz .ssi_make
.ssi_wide_rloop:
    cmp r14, r13
    jle .ssi_make
    ; Back up over continuation bytes to the lead byte of the last character.
    mov rcx, r14
.ssi_wide_back:
    dec rcx
    cmp rcx, r13
    jle .ssi_wide_have
    mov al, [rbx + PyStrObject.data + rcx]
    and al, 0xC0
    cmp al, 0x80
    je .ssi_wide_back
.ssi_wide_have:
    mov [rbp - SSI_W], rcx      ; where that character starts
    lea rdi, [rbx + PyStrObject.data]
    mov rsi, rcx
    call ucase_utf8_get
    mov edi, eax
    mov rsi, [rbp - SSI_CHARS]
    mov rdx, [rbp - SSI_CLEN]
    call str_cp_matches
    test eax, eax
    jz .ssi_make
    mov r14, [rbp - SSI_W]
    jmp .ssi_wide_rloop

.ssi_make:
    ; Unchanged exact str: return self without allocating a copy.
    test r13, r13
    jnz .ssi_alloc
    cmp r14, r12
    jne .ssi_alloc
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    jne .ssi_alloc
    mov rax, rbx
    INCREF rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.ssi_alloc:
    ; The result is a run of the subject's own bytes, and str_new_slice is
    ; where that is worth saying: when the subject is ASCII the result's
    ; code-point count is its byte count, and str_new_heap would rescan for
    ; it -- str_count_codepoints was 17% of a strip() loop.
    mov rdi, rbx
    mov rsi, r13
    mov rdx, r14
    sub rdx, r13
    extern str_new_slice
    call str_new_slice
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.ssi_type_error:
    mov rdx, [rbp - SSI_MODE]
    lea rsi, [rel ssi_name_strip]
    cmp rdx, 1
    jne .ssi_err_not_l
    lea rsi, [rel ssi_name_lstrip]
.ssi_err_not_l:
    cmp rdx, 2
    jne .ssi_err_not_r
    lea rsi, [rel ssi_name_rstrip]
.ssi_err_not_r:
    sub rsp, 128
    mov rdi, rsp
    extern rbt_append_cstr
    call rbt_append_cstr
    mov rdi, rax
    lea rsi, [rel ssi_arg_msg]
    call rbt_append_cstr
    lea rdi, [rel exc_TypeError_type]
    mov rsi, rsp
    call set_exception
    add rsp, 128
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC str_strip_impl

;; ============================================================================
;; str_method_strip(args, nargs) -> new string with both ends stripped
;; args[0]=self, args[1]=chars (optional)
;; ============================================================================
DEF_FUNC_BARE str_method_strip
    mov edx, 3
    jmp str_strip_impl
END_FUNC str_method_strip

;; ============================================================================
;; str_method_startswith(args, nargs) -> bool_true/bool_false
;; args[0]=self, args[1]=prefix
;; ============================================================================
;; ============================================================================
;; str_affix_dispatch(rdi = args, rsi = nargs, rdx = single-affix function)
;;   -> True when any element of a tuple argument matches
;;
;; startswith and endswith accept a tuple of candidates in Python.  Only a
;; single str was accepted here, so "He".startswith(("X", "He")) raised
;; TypeError.
;; Fails: 0
;; ============================================================================
SAD_ARGS  equ 8
SAD_NARGS equ 16
SAD_FN    equ 24
SAD_TUP   equ 32
SAD_IDX   equ 40
SAD_NAME  equ 48            ; the message for an argument that is neither
SAD_FRAME equ 64            ; + 0 pushes = 64

DEF_FUNC_LOCAL str_affix_dispatch, SAD_FRAME
    mov [rbp - SAD_ARGS], rdi
    mov [rbp - SAD_NARGS], rsi
    mov [rbp - SAD_FN], rdx
    mov [rbp - SAD_NAME], rcx

    cmp rsi, 2
    jl .sad_single
    mov rax, [rdi + ARG1]
    V_TEST_PTR rax, rcx
    ja .sad_first_arg
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel tuple_type]
    cmp rcx, rdx
    je .sad_have_tuple
    ; Neither a tuple nor -- as far as this can tell -- a str.  The helper
    ; below checks that, but its message is the one for a TUPLE'S ELEMENT;
    ; CPython words the argument itself differently, and this is where the
    ; two can still be told apart.
    REQUIRE_STR_TYPE rcx, rdx, .sad_first_arg
    jmp .sad_single
.sad_first_arg:
    mov rsi, [rbp - SAD_ARGS]
    mov rsi, [rsi + ARG1]
    mov rdi, [rbp - SAD_NAME]
    call set_type_error_with_name
    RET_NULL
    leave
    ret
.sad_have_tuple:

    mov [rbp - SAD_TUP], rax
    mov qword [rbp - SAD_IDX], 0

.sad_loop:
    mov rax, [rbp - SAD_TUP]
    mov rcx, [rbp - SAD_IDX]
    cmp rcx, [rax + PyTupleObject.ob_size]
    jge .sad_false

    ; Build (self, candidate) plus any start/stop the caller passed.
    sub rsp, 64
    mov rdx, [rbp - SAD_ARGS]
    mov r8, [rdx]
    mov [rsp], r8                       ; self
    mov r9, [rax + PyTupleObject.ob_item]
    mov r9, [r9 + rcx * 8]
    mov [rsp + 8], r9                   ; the candidate
    mov r10, [rbp - SAD_NARGS]
    cmp r10, 3
    jl .sad_no_extra
    mov r8, [rdx + ARG2]
    mov [rsp + 16], r8
    cmp r10, 4
    jl .sad_no_extra
    mov r8, [rdx + ARG3]
    mov [rsp + 24], r8
.sad_no_extra:
    mov rdi, rsp
    mov rsi, [rbp - SAD_NARGS]
    call [rbp - SAD_FN]
    add rsp, 64
    ERR_NULL .sad_fail                  ; a candidate that is not a str

    CMP_SYM rax, bool_true
    je .sad_true

    inc qword [rbp - SAD_IDX]
    jmp .sad_loop

.sad_single:
    mov rdi, [rbp - SAD_ARGS]
    mov rsi, [rbp - SAD_NARGS]
    call [rbp - SAD_FN]
    leave
    ret

.sad_true:
    RET_TRUE
    leave
    ret

.sad_false:
    RET_FALSE
    leave
    ret
.sad_fail:
    RET_NULL
    leave
    ret
END_FUNC str_affix_dispatch

AFF_ARGS  equ 8
AFF_NARGS equ 16
AFF_WPTR  equ 40            ; the 3-word window str_search_window fills
AFF_WLEN  equ 32
AFF_WOFF  equ 24
AFF_FRAME equ 72            ; + 5 pushes = 112, 16-aligned
; startswith keeps three callee-saved registers where endswith keeps five;
; both counts are odd, so both frames are 8 mod 16.
AFF_FRAME3 equ 72           ; + 3 pushes = 96, 16-aligned
;; str_startswith_one(rdi = args, rsi = nargs) -> rax = a Value
;; Fails: 0
DEF_FUNC_LOCAL str_startswith_one, AFF_FRAME3
    push rbx
    push r12
    push r13
    mov [rbp - AFF_ARGS], rdi
    mov [rbp - AFF_NARGS], rsi

    ; Validate args[1] is a string
    mov rax, [rdi + ARG1]         ; args[1]
    V_TEST_PTR rax, rcx
    ja .sw_type_error
    mov rcx, [rax + PyObject.ob_type]
    REQUIRE_STR_TYPE rcx, rdx, .sw_type_error

    mov rbx, [rdi]          ; self
    mov r12, [rdi + ARG1]     ; prefix (args[1])

    mov r13, [r12 + PyStrObject.ob_size]  ; prefix length

    ; start and end narrow the region examined.  They are *code point* indices
    ; and were applied as byte offsets, so "αβαβ".startswith("β", 1) was False:
    ; offset 1 landed inside alpha's two bytes.  str_search_window converts.
    push r14
    push r15
    mov rdi, rbx
    mov rsi, [rbp - AFF_ARGS]
    mov rdx, [rbp - AFF_NARGS]
    lea rcx, [rbp - AFF_WPTR]
    call str_search_window
    ERR_M1 .sw_fail_pop
    test eax, eax
    jz .sw_false_pop
    mov r14, [rbp - AFF_WOFF]       ; window start, in bytes
    mov r15, [rbp - AFF_WLEN]       ; window length, in bytes

    ; The prefix must fit inside the window
    cmp r13, r15
    jg .sw_false_pop

    mov rdi, [rbp - AFF_WPTR]
    lea rsi, [r12 + PyStrObject.data]
    xor ecx, ecx
.sw_cmp:
    cmp rcx, r13
    jge .sw_true_pop
    movzx eax, byte [rdi + rcx]
    cmp al, [rsi + rcx]
    jne .sw_false_pop
    inc rcx
    jmp .sw_cmp

.sw_true_pop:
    pop r15
    pop r14
    jmp .sw_true
.sw_false_pop:
    pop r15
    pop r14
    jmp .sw_false

.sw_true:
    RET_TRUE
    pop r13
    pop r12
    pop rbx
    leave
    ret

.sw_false:
    RET_FALSE
    pop r13
    pop r12
    pop rbx
    leave
    ret

.sw_fail_pop:
    pop r15
    pop r14
    jmp .sw_fail

.sw_type_error:
    ; CPython names the type and says which of the two shapes was wrong: the
    ; dispatcher hands a tuple's elements here one at a time, so this is the
    ; element wording, and the dispatcher itself has the other.
    mov rsi, [rbp - AFF_ARGS]
    mov rsi, [rsi + ARG1]
    CSTRING rdi, `tuple for startswith must only contain str, not \x01`
    call set_type_error_with_name
.sw_fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC str_startswith_one

;; str_method_startswith(rdi = args, rsi = nargs) -> rax = bool Value, or 0 on error
DEF_FUNC_BARE str_method_startswith
    lea rdx, [rel str_startswith_one]
    lea rcx, [rel sad_msg_startswith]
    jmp str_affix_dispatch
END_FUNC str_method_startswith

section .rodata
sad_msg_startswith: db `startswith first arg must be str or a tuple of str, not \x01`, 0
sad_msg_endswith:   db `endswith first arg must be str or a tuple of str, not \x01`, 0
section .text

;; ============================================================================
;; str_method_endswith(args, nargs) -> bool_true/bool_false
;; args[0]=self, args[1]=suffix
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL str_endswith_one, AFF_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov [rbp - AFF_ARGS], rdi
    mov [rbp - AFF_NARGS], rsi

    ; Validate args[1] is a string
    mov rax, [rdi + ARG1]         ; args[1]
    V_TEST_PTR rax, rcx
    ja .ew_type_error
    mov rcx, [rax + PyObject.ob_type]
    REQUIRE_STR_TYPE rcx, rdx, .ew_type_error

    mov rbx, [rdi]          ; self
    mov r12, [rdi + ARG1]     ; suffix
    mov r13, [r12 + PyStrObject.ob_size]  ; suffix length
    mov r14, [rbx + PyStrObject.ob_size]  ; self length

    ; start and end narrow the region examined.  Code point indices, applied as
    ; byte offsets until now -- the same bug startswith had.
    mov rdi, rbx
    mov rsi, [rbp - AFF_ARGS]
    mov rdx, [rbp - AFF_NARGS]
    lea rcx, [rbp - AFF_WPTR]
    call str_search_window
    ERR_M1 .ew_fail_pop
    test eax, eax
    jz .ew_false_pop
    mov r14, [rbp - AFF_WPTR]       ; window base pointer
    mov r15, [rbp - AFF_WLEN]       ; window length, in bytes

    ; The suffix must fit inside the window
    cmp r13, r15
    jg .ew_false_pop

    lea rdi, [r14 + r15]
    sub rdi, r13                    ; the window's last suffix_len bytes
    lea rsi, [r12 + PyStrObject.data]
    xor ecx, ecx
.ew_cmp:
    cmp rcx, r13
    jge .ew_true_pop
    movzx eax, byte [rdi + rcx]
    cmp al, [rsi + rcx]
    jne .ew_false_pop
    inc rcx
    jmp .ew_cmp

.ew_true_pop:
    jmp .ew_true
.ew_false_pop:
    jmp .ew_false

.ew_true:
    RET_TRUE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.ew_false:
    RET_FALSE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.ew_fail_pop:
    jmp .ew_fail

.ew_type_error:
    ; CPython names the type and says which of the two shapes was wrong: the
    ; dispatcher hands a tuple's elements here one at a time, so this is the
    ; element wording, and the dispatcher itself has the other.
    mov rsi, [rbp - AFF_ARGS]
    mov rsi, [rsi + ARG1]
    CSTRING rdi, `tuple for endswith must only contain str, not \x01`
    call set_type_error_with_name
.ew_fail:
    RET_NULL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC str_endswith_one

;; str_method_endswith(rdi = args, rsi = nargs) -> rax = bool Value, or 0 on error
DEF_FUNC_BARE str_method_endswith
    lea rdx, [rel str_endswith_one]
    lea rcx, [rel sad_msg_endswith]
    jmp str_affix_dispatch
END_FUNC str_method_endswith

;; ============================================================================
;; str_method_find(args, nargs) -> SmallInt code point index, or -1
;; args[0]=self, args[1]=substr, args[2]=start, args[3]=end
;;
;; str_find_impl carries find, rfind, index and rindex; they differ only in
;; which direction the scan runs and in what a miss does.  Both of those used
;; to ignore start and end outright -- "abcabc".find("b", 3) was 1 -- and both
;; searched with the C-string ap_strstr, so they also stopped at the first NUL:
;; "a\x00b".find("b") was -1.
;;
;; edx on entry is a bitmask: bit 0 = scan in reverse, bit 1 = raise
;; ValueError on a miss instead of returning -1.  So 0 = find, 1 = rfind,
;; 2 = index, 3 = rindex.
;; Fails: 0
;; ============================================================================
extern str_search_window
extern ap_memfind
extern ap_memrfind
extern str_byte_to_cp

FND_ARGS  equ 8
FND_NARGS equ 16
FND_SELF  equ 24
FND_DIR   equ 32
FND_WPTR  equ 56            ; the 3-word window: 56, 48, 40
FND_WLEN  equ 48
FND_FRAME equ 64            ; + 0 pushes = 64
DEF_FUNC str_find_impl, FND_FRAME
    mov [rbp - FND_ARGS], rdi
    mov [rbp - FND_NARGS], rsi
    mov [rbp - FND_DIR], rdx

    mov rax, [rdi + ARG1]              ; args[1]
    V_TEST_PTR rax, rcx
    ja .find_type_error
    mov rcx, [rax + PyObject.ob_type]
    REQUIRE_STR_TYPE rcx, rdx, .find_type_error

    mov rcx, [rdi]                  ; self
    mov [rbp - FND_SELF], rcx

    mov rdi, rcx
    mov rsi, [rbp - FND_ARGS]
    mov rdx, [rbp - FND_NARGS]
    lea rcx, [rbp - FND_WPTR]
    call str_search_window
    ERR_M1 .find_fail
    test eax, eax
    jz .find_not_found

    mov rdi, [rbp - FND_WPTR]
    mov rsi, [rbp - FND_WLEN]
    mov rdx, [rbp - FND_ARGS]
    mov rdx, [rdx + ARG1]              ; the needle
    mov rcx, [rdx + PyStrObject.ob_size]
    lea rdx, [rdx + PyStrObject.data]
    test qword [rbp - FND_DIR], 1
    jnz .find_reverse
    call ap_memfind
    jmp .find_have_hit
.find_reverse:
    call ap_memrfind
.find_have_hit:
    test rax, rax
    jz .find_not_found

    ; A pointer into self.data; Python wants a code point index.
    mov rdi, [rbp - FND_SELF]
    sub rax, rdi
    sub rax, PyStrObject.data
    mov rsi, rax
    call str_byte_to_cp
    mov rdi, rax
    call val_from_i64
    leave
    ret

.find_not_found:
    test qword [rbp - FND_DIR], 2
    jnz .find_missing
    mov rdi, -1
    call val_from_i64
    leave
    ret

.find_missing:
    SET_EXC exc_ValueError_type, "substring not found"
    RET_NULL
    leave
    ret

.find_type_error:
    mov rsi, [rbp - AFF_ARGS]
    mov rsi, [rsi + 8]
    CSTRING rdi, `must be str, not \x01`
    call set_type_error_with_name
.find_fail:
    RET_NULL
    leave
    ret
END_FUNC str_find_impl

;; str_method_find(rdi = args, rsi = nargs) -> rax = int Value, or 0 on error
DEF_FUNC_BARE str_method_find
    xor edx, edx
    jmp str_find_impl
END_FUNC str_method_find

;; ============================================================================
;; str_method_replace(args, nargs) -> new string with replacements
;; args[0]=self, args[1]=old, args[2]=new
;; Uses callee-saved regs for key state, stack locals for buffer management.
;; Fails: 0
;; ============================================================================
RPL_BUF    equ 48           ; the growing result buffer
RPL_ALLOC  equ 56           ; its allocated size
RPL_WPOS   equ 64           ; how much of it is written
RPL_SLEN   equ 72           ; self's length in bytes
RPL_LEFT   equ 80           ; replacements still allowed, -1 = unlimited
RPL_ARGS   equ 88
RPL_TMP    equ 96           ; a temporary held across a call
RPL_FPOS   equ 104          ; where the current match was found
RPL_LOCALS equ 72           ; + 5 pushes = 112, 16-aligned
DEF_FUNC str_method_replace
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, RPL_LOCALS

    ; Validate args[1] is a string
    mov rax, [rdi + ARG1]         ; args[1]
    V_TEST_PTR rax, rcx
    ja .repl_type_error1
    mov rcx, [rax + PyObject.ob_type]
    REQUIRE_STR_TYPE rcx, rdx, .repl_type_error1

    ; Validate args[2] is a string
    mov rax, [rdi + ARG2]         ; args[2]
    V_TEST_PTR rax, rcx
    ja .repl_type_error2
    mov rcx, [rax + PyObject.ob_type]
    REQUIRE_STR_TYPE rcx, rdx, .repl_type_error2

    ; The third argument caps how many replacements happen, and was ignored:
    ; "aXbXc".replace("X", "-", 1) replaced both.  A negative count means
    ; unlimited, which is also what its absence means.
    mov qword [rbp - RPL_LEFT], -1
    cmp rsi, 4
    jl .repl_count_done
    mov [rbp - RPL_ARGS], rdi
    mov rdi, [rdi + ARG3]         ; args[3]
    call obj_as_index
    ERR_M1 .repl_fail
    mov rdi, [rbp - RPL_ARGS]
    test rax, rax
    js .repl_count_done
    mov [rbp - RPL_LEFT], rax
.repl_count_done:

    ; rbx = self, r12 = old_str, r13 = new_str, r14 = self_len, r15 = scan_pos
    mov rbx, [rdi]          ; self
    mov r12, [rdi + ARG1]     ; old
    mov r13, [rdi + ARG2]     ; new
    mov r14, [rbx + PyStrObject.ob_size]
    mov [rbp - RPL_SLEN], r14

    ; Exact str no-op fast path: count == 0 or (old == new)
    IS_OBJ_TYPE rbx, str_type
    jne .replace_not_noop
    cmp qword [rbp - RPL_LEFT], 0
    je .replace_ret_self
    cmp r12, r13
    je .replace_ret_self
    mov rax, [r12 + PyStrObject.ob_size]
    cmp rax, [r13 + PyStrObject.ob_size]
    jne .replace_not_noop
    test rax, rax
    jz .replace_ret_self
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [r13 + PyStrObject.data]
    mov rdx, rax
    extern ap_memcmp
    call ap_memcmp
    test eax, eax
    jz .replace_ret_self
.replace_not_noop:

    ; If old_str is empty, interleave new_str between each char
    cmp qword [r12 + PyStrObject.ob_size], 0
    je .replace_interleave

    ; Allocate initial buffer: self_len * 2 + 64
    lea rdi, [r14 * 2 + 64]
    mov [rbp - RPL_ALLOC], rdi       ; buf_alloc
    call ap_malloc
    mov [rbp - RPL_BUF], rax       ; buf_ptr
    mov qword [rbp - RPL_WPOS], 0   ; write_pos = 0

    xor r15d, r15d          ; r15 = scan position

.replace_scan:
    cmp qword [rbp - RPL_LEFT], 0
    je .replace_copy_tail       ; the count is spent; the rest stays as it is

    ; Check if remaining text is long enough for old_str
    mov rax, r14
    sub rax, r15
    cmp rax, [r12 + PyStrObject.ob_size]
    jl .replace_copy_tail

    ; Search for old_str from scan pos.  ap_strstr stopped at the first NUL,
    ; so "a\x00b".replace("b", "!") left the string alone.
    lea rdi, [rbx + PyStrObject.data]
    add rdi, r15
    mov rsi, r14
    sub rsi, r15
    lea rdx, [r12 + PyStrObject.data]
    mov rcx, [r12 + PyStrObject.ob_size]
    call ap_memfind
    test rax, rax
    jz .replace_copy_tail

    ; Found at rax; compute found_pos relative to self.data start
    lea rcx, [rbx + PyStrObject.data]
    sub rax, rcx            ; rax = found_pos (absolute index in self)
    mov [rbp - RPL_FPOS], rax   ; save found_pos

    ; --- ensure buffer space ---
    mov rcx, rax
    sub rcx, r15            ; prefix_len = found_pos - scan_pos
    mov rdx, [rbp - RPL_WPOS]       ; write_pos
    add rdx, rcx
    add rdx, [r13 + PyStrObject.ob_size]
    add rdx, r14            ; generous upper bound for rest
    cmp rdx, [rbp - RPL_ALLOC]
    jl .replace_space_ok
    shl rdx, 1
    mov rdi, rdx
    call mem_fits
    ERR_NULL .replace_no_memory
    mov [rbp - RPL_ALLOC], rdx
    mov rdi, [rbp - RPL_BUF]
    mov rsi, rdx
    call ap_realloc
    mov [rbp - RPL_BUF], rax
.replace_space_ok:

    ; --- copy prefix: bytes from scan_pos to found_pos ---
    mov rax, [rbp - RPL_FPOS]   ; found_pos
    mov rcx, rax
    sub rcx, r15            ; prefix_len
    test rcx, rcx
    jz .replace_no_prefix

    mov rdi, [rbp - RPL_BUF]
    add rdi, [rbp - RPL_WPOS]
    lea rsi, [rbx + PyStrObject.data]
    add rsi, r15
    mov rdx, rcx
    mov [rbp - RPL_TMP], rcx
    call ap_memcpy
    mov rcx, [rbp - RPL_TMP]
    add [rbp - RPL_WPOS], rcx

.replace_no_prefix:
    ; --- copy new_str ---
    mov rcx, [r13 + PyStrObject.ob_size]
    test rcx, rcx
    jz .replace_adv

    mov rdi, [rbp - RPL_BUF]
    add rdi, [rbp - RPL_WPOS]
    lea rsi, [r13 + PyStrObject.data]
    mov rdx, rcx
    mov [rbp - RPL_TMP], rcx
    call ap_memcpy
    mov rcx, [rbp - RPL_TMP]
    add [rbp - RPL_WPOS], rcx

.replace_adv:
    cmp qword [rbp - RPL_LEFT], 0
    jl .replace_adv_unlimited
    dec qword [rbp - RPL_LEFT]
.replace_adv_unlimited:
    mov rax, [rbp - RPL_FPOS]   ; found_pos
    add rax, [r12 + PyStrObject.ob_size]
    mov r15, rax            ; advance scan past old_str
    jmp .replace_scan

.replace_copy_tail:
    ; No match found at all: return exact str self without allocating
    test r15, r15
    jnz .replace_do_tail
    IS_OBJ_TYPE rbx, str_type
    jne .replace_do_tail
    mov rdi, [rbp - RPL_BUF]
    call ap_free
.replace_ret_self:
    INCREF rbx
    mov rax, rbx
    add rsp, RPL_LOCALS
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.replace_do_tail:
    ; Copy remaining bytes from scan_pos to end
    mov rcx, r14
    sub rcx, r15
    test rcx, rcx
    jz .replace_make_str

    mov rdi, [rbp - RPL_BUF]
    add rdi, [rbp - RPL_WPOS]
    lea rsi, [rbx + PyStrObject.data]
    add rsi, r15
    mov rdx, rcx
    mov [rbp - RPL_TMP], rcx
    call ap_memcpy
    mov rcx, [rbp - RPL_TMP]
    add [rbp - RPL_WPOS], rcx

.replace_make_str:
    mov rdi, [rbp - RPL_BUF]
    mov rsi, [rbp - RPL_WPOS]       ; result length
    call str_new
    mov [rbp - RPL_TMP], rax

    mov rdi, [rbp - RPL_BUF]
    call ap_free

    mov rax, [rbp - RPL_TMP]
    add rsp, RPL_LOCALS
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.replace_interleave:
    ; Interleave: insert new_str before each char and after last
    ; Result = new + ch0 + new + ch1 + ... + ch(n-1) + new
    ; Result len = (self_len + 1) * new_len + self_len
    mov rcx, [r13 + PyStrObject.ob_size]  ; new_len
    lea rax, [r14 + 1]         ; self_len + 1
    imul rax, rcx              ; (self_len + 1) * new_len
    add rax, r14               ; + self_len
    inc rax                         ; + NUL
    mov [rbp - RPL_ALLOC], rax          ; buf_alloc
    mov qword [rbp - RPL_BUF], 0
    lea rdi, [rax*2]                ; here and in the result
    call mem_fits
    ERR_NULL .replace_no_memory
    mov rdi, [rbp - RPL_ALLOC]
    call ap_malloc
    mov [rbp - RPL_BUF], rax          ; buf_ptr
    mov qword [rbp - RPL_WPOS], 0      ; write_pos = 0

    xor r15d, r15d             ; scan_pos = 0

.ri_loop:
    cmp qword [rbp - RPL_LEFT], 0
    je .ri_tail                 ; the count is spent
    ; Copy new_str
    mov rcx, [r13 + PyStrObject.ob_size]
    test rcx, rcx
    jz .ri_skip_new
    mov rdi, [rbp - RPL_BUF]
    add rdi, [rbp - RPL_WPOS]
    lea rsi, [r13 + PyStrObject.data]
    mov rdx, rcx
    mov [rbp - RPL_TMP], rcx
    call ap_memcpy
    mov rcx, [rbp - RPL_TMP]
    add [rbp - RPL_WPOS], rcx
.ri_skip_new:
    cmp qword [rbp - RPL_LEFT], 0
    jl .ri_unlimited
    dec qword [rbp - RPL_LEFT]
.ri_unlimited:
    ; Check if all chars copied
    cmp r15, r14
    jge .replace_make_str

    ; Copy one *code point* from self, not one byte: inserting between the
    ; bytes of a multi-byte character split it, so "αβ".replace("", "-") came
    ; back as four mojibake halves instead of "-α-β-".  r15 is callee-saved,
    ; so str_cp_width preserves it.
    lea rdi, [rbx + PyStrObject.data]
    mov rsi, r14
    mov rdx, r15
    call str_cp_width
    mov rcx, rax                ; the character's width in bytes
    mov rdi, [rbp - RPL_BUF]
    add rdi, [rbp - RPL_WPOS]
    lea rsi, [rbx + PyStrObject.data]
    add rsi, r15
    mov rdx, rcx
    mov [rbp - RPL_TMP], rcx
    call ap_memcpy
    mov rcx, [rbp - RPL_TMP]
    add [rbp - RPL_WPOS], rcx
    add r15, rcx
    jmp .ri_loop

.ri_tail:
    ; The count ran out; everything still unscanned is copied verbatim.
    mov rcx, r14
    sub rcx, r15
    test rcx, rcx
    jz .replace_make_str
    mov rdi, [rbp - RPL_BUF]
    add rdi, [rbp - RPL_WPOS]
    lea rsi, [rbx + PyStrObject.data]
    add rsi, r15
    mov rdx, rcx
    mov [rbp - RPL_TMP], rcx
    call ap_memcpy
    mov rcx, [rbp - RPL_TMP]
    add [rbp - RPL_WPOS], rcx
    jmp .replace_make_str

.repl_type_error1:
    ; The offending object is still in rax: neither the tag test nor
    ; REQUIRE_STR_TYPE touches it.  CPython names it, and says WHICH
    ; argument.
    mov rsi, rax
    CSTRING rdi, `replace() argument 1 must be str, not \x02`
    call set_type_error_with_name
    jmp .repl_fail
.repl_type_error2:
    mov rsi, rax
    CSTRING rdi, `replace() argument 2 must be str, not \x02`
    call set_type_error_with_name
.repl_fail:
    xor eax, eax
    add rsp, RPL_LOCALS
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.replace_no_memory:
    mov rdi, [rbp - RPL_BUF]
    call ap_free
    RET_NULL
    add rsp, RPL_LOCALS
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC str_method_replace

;; ============================================================================
;; str_method_join(args, nargs) -> new string
;; args[0]=self (separator), args[1]=list
;; self.join(iterable)
;; Regs: rbx=self(sep), r12=list, r13=count, r14=sep_len
;; Stack: the SJ_* slots below
;; ============================================================================
extern tuple_type_call

; Release the sequence join() materialised for itself, if it made one.
%macro JOIN_RELEASE_TMP 0
    mov rdi, [rbp - SJ_TMP]
    test rdi, rdi
    jz %%no_tmp
    mov qword [rbp - SJ_TMP], 0
    call obj_decref
%%no_tmp:
%endmacro

SJ_TOTAL equ 48
SJ_BUF   equ 56
SJ_POS   equ 64
SJ_TMP   equ 72         ; materialised sequence, owned, or 0
SJ_CPLEN equ 80         ; code points in the result, summed rather than rescanned
SJ_RESULT equ 88        ; the PyStrObject being built
SJ_ITEM  equ 96         ; join_type_error: the offending item
SJ_IDX   equ 104        ; and its index
SJ_LOCALS equ 72        ; + 5 pushes = 112, 16-aligned
;; str_method_join(rdi = args, rsi = nargs) -> rax = a Value
;; Fails: 0
DEF_FUNC str_method_join
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, SJ_LOCALS

    ; Load separator
    mov r15, rdi             ; save args ptr (r15 free until later)
    mov rbx, [rdi]           ; self (separator)
    INCREF rbx               ; borrow → own
    mov r12, [r15 + ARG1]       ; args[1] = the sequence Value

    ; The loop below indexes ob_item directly, which only a list or a tuple
    ; has.  join() takes any iterable, so materialise anything else (generators,
    ; sets, strs, dicts, etc.) before walking it.
    mov qword [rbp - SJ_TMP], 0
    V_TEST_PTR_M [r15 + ARG1], rax
    ja .join_materialise
    mov rax, [r12 + PyObject.ob_type]
    IS_TYPE rax, list_type
    je .join_seq_ready
    IS_TYPE rax, tuple_type
    je .join_seq_ready
.join_materialise:
    ; A non-iterable is join's own refusal, not the iterator protocol's:
    ; CPython says "can only join an iterable" where tuple() would say
    ; "'int' object is not iterable".
    mov rdi, [r15 + ARG1]
    extern get_iterator_opt
    call get_iterator_opt       ; err: 0 when there is no iterator to be had; .join_iter_miss tells that from a raise
    test rax, rax
    jz .join_iter_miss
    mov rdi, rax
    call obj_decref             ; only the answer was wanted
    lea rdi, [rel tuple_type]
    lea rsi, [r15 + ARG1]
    mov edx, 1
    call tuple_type_call      ; err: the 0 is tested just below
    ; It can fail: draining the iterable runs whatever produced it, and a
    ; generator that raises part way through leaves NULL here with the
    ; exception already pending.  `"".join(codecs.iterdecode(gen, "idna"))`
    ; is exactly that, and this read ob_size off the NULL.
    test rax, rax
    jz .join_materialise_failed
    mov [rbp - SJ_TMP], rax
    mov r12, rax
.join_seq_ready:
    OBJ_LOCK r12
    mov r13, [r12 + PyListObject.ob_size]  ; item count
    mov r14, [rbx + PyStrObject.ob_size]   ; sep length

    ; If list is empty, return empty string
    test r13, r13
    jz .join_unlock_empty

    cmp r13, 1
    jne .join_sized
    mov rax, [r12 + PyListObject.ob_item]
    mov rax, [rax]
    V_TEST_PTR rax, rcx
    ja .join_sized
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .join_sized
    INCREF rax
    mov [rbp - SJ_RESULT], rax
    OBJ_UNLOCK r12
    jmp .join_return

.join_sized:
    ; First pass: compute total length (keep items pointer in r10, avoid push/pop).
    xor r15d, r15d          ; r15 = total data length
    xor r9d, r9d            ; r9 = total code-point length
    mov r10, [r12 + PyListObject.ob_item]
    xor ecx, ecx
.join_len_loop:
    cmp rcx, r13
    jge .join_len_done
    mov rax, [r10 + rcx * 8]    ; element Value
    ; Verify element is a heap pointer and a str
    V_TEST_PTR rax, rsi
    ja .join_type_error
    mov rdi, [rax + PyObject.ob_type]
    REQUIRE_STR_TYPE rdi, r8, .join_type_error
    add r15, [rax + PyStrObject.ob_size]
    ; Joining whole strings adds their code-point counts directly, avoiding a
    ; rescan of the finished buffer.
    add r9, [rax + PyStrObject.ob_length]
    inc rcx
    jmp .join_len_loop

.join_len_done:
    mov [rbp - SJ_CPLEN], r9
    ; Add separator lengths: sep_len * (count - 1)
    mov rax, r13
    dec rax
    imul rax, r14
    add r15, rax
    mov [rbp - SJ_TOTAL], r15   ; total_len
    ; and the separator's code points, the same way
    mov rax, r13
    dec rax
    imul rax, [rbx + PyStrObject.ob_length]
    add [rbp - SJ_CPLEN], rax

    ; Allocate the RESULT, not a scratch buffer.  The pieces are copied into
    ; it once; there is no second malloc, no second copy and no rescan.
    mov rdi, r15
    call mem_fits
    ERR_NULL .join_no_memory
    mov rsi, [rbp - SJ_CPLEN]
    call str_alloc_bytes
    mov [rbp - SJ_RESULT], rax
    lea r15, [rax + PyStrObject.data] ; r15 = live write cursor

    ; Second pass: copy data
    xor ecx, ecx
    mov r10, [r12 + PyListObject.ob_item]
    test r14, r14
    jnz .join_copy_loop

    ; Fast path: empty separator ("".join(seq)) — inline copies up to 16B.
.join_empty_sep_loop:
    cmp rcx, r13
    jge .join_make_str
    mov rax, [r10 + rcx * 8]
    mov rdx, [rax + PyStrObject.ob_size]
    cmp rdx, 16
    ja .join_es_big
    cmp rdx, 8
    jb .join_es_under8
    mov rsi, [rax + PyStrObject.data]
    mov [r15], rsi
    mov rsi, [rax + PyStrObject.data + rdx - 8]
    mov [r15 + rdx - 8], rsi
    add r15, rdx
    inc rcx
    jmp .join_empty_sep_loop
.join_es_under8:
    cmp rdx, 4
    jb .join_es_under4
    mov esi, [rax + PyStrObject.data]
    mov [r15], esi
    mov esi, [rax + PyStrObject.data + rdx - 4]
    mov [r15 + rdx - 4], esi
    add r15, rdx
    inc rcx
    jmp .join_empty_sep_loop
.join_es_under4:
    cmp rdx, 1
    jb .join_es_next
    je .join_es_1
    movzx esi, word [rax + PyStrObject.data]
    mov [r15], si
    movzx esi, word [rax + PyStrObject.data + rdx - 2]
    mov [r15 + rdx - 2], si
    add r15, rdx
    inc rcx
    jmp .join_empty_sep_loop
.join_es_1:
    mov al, [rax + PyStrObject.data]
    mov [r15], al
    inc r15
    inc rcx
    jmp .join_empty_sep_loop
.join_es_big:
    push rcx
    push rdx
    mov rdi, r15
    lea rsi, [rax + PyStrObject.data]
    call ap_memcpy
    pop rdx
    pop rcx
    add r15, rdx
    mov r10, [r12 + PyListObject.ob_item]
.join_es_next:
    inc rcx
    jmp .join_empty_sep_loop

.join_copy_loop:
    cmp rcx, r13
    jge .join_make_str

    ; If not the first item, copy non-empty separator (inline 1..8 bytes).
    test rcx, rcx
    jz .join_no_sep
    cmp r14, 1
    je .join_sep_1
    cmp r14, 2
    je .join_sep_2
    cmp r14, 8
    ja .join_sep_memcpy
    cmp r14, 4
    jb .join_sep_3
    mov esi, [rbx + PyStrObject.data]
    mov [r15], esi
    mov esi, [rbx + PyStrObject.data + r14 - 4]
    mov [r15 + r14 - 4], esi
    add r15, r14
    jmp .join_no_sep
.join_sep_3:
    movzx eax, word [rbx + PyStrObject.data]
    mov [r15], ax
    mov al, [rbx + PyStrObject.data + 2]
    mov [r15 + 2], al
    add r15, 3
    jmp .join_no_sep
.join_sep_2:
    movzx eax, word [rbx + PyStrObject.data]
    mov [r15], ax
    add r15, 2
    jmp .join_no_sep
.join_sep_1:
    mov al, [rbx + PyStrObject.data]
    mov [r15], al
    inc r15
    jmp .join_no_sep
.join_sep_memcpy:
    push rcx
    sub rsp, 8
    mov rdi, r15
    lea rsi, [rbx + PyStrObject.data]
    mov rdx, r14
    call ap_memcpy
    add rsp, 8
    pop rcx
    add r15, r14
    mov r10, [r12 + PyListObject.ob_item]

.join_no_sep:
    mov rax, [r10 + rcx * 8]    ; item payload
    mov rdx, [rax + PyStrObject.ob_size]
    cmp rdx, 16
    ja .join_item_big
    cmp rdx, 8
    jb .join_item_under8
    mov rsi, [rax + PyStrObject.data]
    mov [r15], rsi
    mov rsi, [rax + PyStrObject.data + rdx - 8]
    mov [r15 + rdx - 8], rsi
    add r15, rdx
    inc rcx
    jmp .join_copy_loop
.join_item_under8:
    cmp rdx, 4
    jb .join_item_under4
    mov esi, [rax + PyStrObject.data]
    mov [r15], esi
    mov esi, [rax + PyStrObject.data + rdx - 4]
    mov [r15 + rdx - 4], esi
    add r15, rdx
    inc rcx
    jmp .join_copy_loop
.join_item_under4:
    cmp rdx, 1
    jb .join_item_next
    je .join_item_1
    movzx esi, word [rax + PyStrObject.data]
    mov [r15], si
    movzx esi, word [rax + PyStrObject.data + rdx - 2]
    mov [r15 + rdx - 2], si
    add r15, rdx
    inc rcx
    jmp .join_copy_loop
.join_item_1:
    mov al, [rax + PyStrObject.data]
    mov [r15], al
    inc r15
    inc rcx
    jmp .join_copy_loop
.join_item_big:
    push rcx
    push rdx
    mov rdi, r15
    lea rsi, [rax + PyStrObject.data]
    call ap_memcpy
    pop rdx
    pop rcx
    add r15, rdx
    mov r10, [r12 + PyListObject.ob_item]
.join_item_next:
    inc rcx
    jmp .join_copy_loop

.join_make_str:
    OBJ_UNLOCK r12
.join_return:
    ; DECREF owned separator
    mov rdi, rbx
    call obj_decref
    JOIN_RELEASE_TMP

    mov rax, [rbp - SJ_RESULT]
    add rsp, SJ_LOCALS
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.join_unlock_empty:
    OBJ_UNLOCK r12
.join_empty:
    ; DECREF owned separator
    mov rdi, rbx
    call obj_decref
    JOIN_RELEASE_TMP

    lea rdi, [rel empty_str_cstr]
    call str_from_cstr_heap
    add rsp, SJ_LOCALS
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.join_no_memory:
    OBJ_UNLOCK r12
    mov rdi, rbx
    call obj_decref             ; the separator this borrowed
    JOIN_RELEASE_TMP
    jmp .join_fail

.join_materialise_failed:
    ; Nothing to raise: whatever the iterable did is already pending, and this
    ; hands back the NULL that says so.
    mov rdi, rbx
    call obj_decref             ; the separator this borrowed
.join_fail:
    xor eax, eax
    xor edx, edx
    add rsp, SJ_LOCALS
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.join_not_iterable:
    mov rdi, rbx
    call obj_decref             ; the separator this borrowed
    SET_EXC exc_TypeError_type, "can only join an iterable"
    jmp .join_fail
.join_iter_miss:                ; not iterable -- or its __iter__ raised
    cmp qword [gs:ThreadState.current_exception], 0
    je .join_not_iterable
    mov rdi, rbx
    call obj_decref
    jmp .join_fail

.join_type_error:
    mov rax, [r12 + PyListObject.ob_item]
    mov rax, [rax + rcx * 8]
    mov [rbp - SJ_IDX], rcx
    mov [rbp - SJ_ITEM], rax
    mov rdi, rax
    INCREF_V rdi, rdx
    OBJ_UNLOCK r12
    mov rdi, rbx
    call obj_decref         ; DECREF owned separator
    JOIN_RELEASE_TMP
    mov rdi, [rbp - SJ_ITEM]    ; the offending item, held by the count above
    extern value_type
    call value_type
    mov rsi, rax
    CSTRING rdi, `: expected str instance, \x01 found`
    extern type_name_message
    call type_name_message
    mov rdx, rax
    mov rsi, [rbp - SJ_IDX]     ; the index
    CSTRING rdi, "sequence item "
    extern set_type_error_counted
    call set_type_error_counted
    mov rdi, [rbp - SJ_ITEM]    ; the item, and the reference taken above
    DECREF_V rdi, rcx
    jmp .join_fail
END_FUNC str_method_join

;; ============================================================================
;; str_method_split(args, nargs) -> list of strings
;; If nargs==1: split by whitespace
;; If nargs==2: split by args[1]
;; ============================================================================
;; ============================================================================
;; str_split_impl(rdi = args, rsi = nargs, edx = from_right) -> list
;;
;; One implementation for split and rsplit.  maxsplit was accepted and
;; ignored by both, and rsplit was a plain jump to split -- so
;; "a-b-c".rsplit("-", 1) returned three pieces instead of ['a-b', 'c'].
;;
;; With no separator the split is on runs of whitespace and leading and
;; trailing whitespace produce no empty pieces; with one, every occurrence
;; separates, so "a,,b".split(",") is three pieces.
;; Fails: 0
;; ============================================================================
SPI_SELF   equ 8
SPI_SEP    equ 16        ; separator data, or 0 for whitespace
SPI_SEPLEN equ 24
SPI_MAX    equ 32        ; remaining splits allowed, -1 for no limit
SPI_LIST   equ 40
SPI_RIGHT  equ 48
SPI_LEN    equ 56
SPI_ASCII  equ 64           ; the haystack is ASCII, so every piece is too
SPI_SEPV   equ 72           ; resolved sep Value (0 = default None)
SPI_MAXV   equ 80           ; resolved maxsplit Value (0 = default -1)
SPI_END    equ 88           ; end pointer for single-pass UTF-8 sep=1 split
SPI_FRAME  equ 96           ; + 4 pushes = 128, still 16-aligned

DEF_FUNC_LOCAL str_split_impl, SPI_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov [rbp - SPI_RIGHT], rdx
    mov rbx, [rdi]                  ; self
    mov [rbp - SPI_SELF], rbx
    mov rax, [rbx + PyStrObject.ob_size]
    mov [rbp - SPI_LEN], rax
    mov qword [rbp - SPI_SEP], 0
    mov qword [rbp - SPI_SEPLEN], 0
    mov qword [rbp - SPI_MAX], -1
    mov qword [rbp - SPI_SEPV], 0
    mov qword [rbp - SPI_MAXV], 0

    ; Resolve positional + keyword args (sep=None, maxsplit=-1)
    mov r12, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov r13, rsi                    ; npos = nargs
    test r12, r12
    jz .spi_pos_args
    sub r13, [r12 + PyTupleObject.ob_size]
.spi_pos_args:
    cmp r13, 2
    jl .spi_kw_args
    mov rax, [rdi + ARG1]
    mov [rbp - SPI_SEPV], rax
    cmp r13, 3
    jl .spi_kw_args
    mov rax, [rdi + ARG2]
    mov [rbp - SPI_MAXV], rax
.spi_kw_args:
    test r12, r12
    jz .spi_apply_args
    mov r14, [r12 + PyTupleObject.ob_size]
    push rdi                        ; save args across ap_strcmp
    sub rsp, 8
    xor ecx, ecx
.spi_kw_loop:
    cmp rcx, r14
    jge .spi_kw_done
    mov rax, [r12 + PyTupleObject.ob_item]
    mov r8, [rax + rcx*8]
    mov rax, [rsp + 8]              ; args
    mov r9, r13
    add r9, rcx
    mov r9, [rax + r9*8]            ; kw value
    push rcx
    push r9
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "sep"
    extern ap_strcmp
    call ap_strcmp
    pop r9
    pop rcx
    test eax, eax
    jnz .spi_kw_chk_max
    mov [rbp - SPI_SEPV], r9
    jmp .spi_kw_next
.spi_kw_chk_max:
    push rcx
    push r9
    mov rax, [r12 + PyTupleObject.ob_item]
    mov r8, [rax + rcx*8]
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "maxsplit"
    call ap_strcmp
    pop r9
    pop rcx
    test eax, eax
    jnz .spi_kw_bad
    mov [rbp - SPI_MAXV], r9
.spi_kw_next:
    inc rcx
    jmp .spi_kw_loop
.spi_kw_bad:
    add rsp, 16
    SET_EXC exc_TypeError_type, "split() got an unexpected keyword argument"
    jmp .spi_fail
.spi_kw_done:
    add rsp, 16

.spi_apply_args:
    mov rax, [rbp - SPI_SEPV]
    test rax, rax
    jz .spi_check_max
    LOAD_NONE rcx
    cmp rax, rcx
    je .spi_check_max
    V_TEST_PTR rax, rcx
    ja .spi_type_error
    mov rcx, [rax + PyObject.ob_type]
    REQUIRE_STR_TYPE rcx, rdx, .spi_type_error
    mov rcx, [rax + PyStrObject.ob_size]
    test rcx, rcx
    jz .spi_empty_sep
    mov [rbp - SPI_SEPLEN], rcx
    lea rcx, [rax + PyStrObject.data]
    mov [rbp - SPI_SEP], rcx

.spi_check_max:
    mov rdi, [rbp - SPI_MAXV]
    test rdi, rdi
    jz .spi_ready
    call obj_as_index
    ERR_M1 .spi_fail
    test rax, rax
    js .spi_ready                   ; a negative maxsplit means no limit
    mov [rbp - SPI_MAX], rax

.spi_ready:
    ; If the haystack is ASCII then so is every piece of it, and each piece's
    ; code-point count is its byte count.  Without this every piece went
    ; through str_new_heap -> str_set_length -> str_count_codepoints, whose
    ; ASCII probe is cheap per byte and expensive per CALL -- pieces are short,
    ; and it was 11% of a split.
    mov rax, [rbx + PyStrObject.ob_size]
    xor ecx, ecx
    cmp rax, [rbx + PyStrObject.ob_length]
    sete cl
    mov [rbp - SPI_ASCII], rcx

    xor edi, edi
    call list_new
    mov [rbp - SPI_LIST], rax

    cmp qword [rbp - SPI_SEP], 0
    je .spi_whitespace

    ; ---- explicit separator ------------------------------------------------
    cmp qword [rbp - SPI_RIGHT], 0
    jne .spi_sep_right

    ; Single-pass UTF-8 split for 1-byte ASCII separator on a non-ASCII string:
    ; locates the separator and counts each piece's code points in one scan,
    ; avoiding per-piece ap_memfind/ap_memchr and str_count_codepoints calls.
    cmp qword [rbp - SPI_ASCII], 0
    jne .spi_sep_start
    cmp qword [rbp - SPI_SEPLEN], 1
    jne .spi_sep_start
    mov rax, [rbp - SPI_SEP]
    movzx r9d, byte [rax]
    test r9b, 0x80
    jnz .spi_sep_start

    lea r12, [rbx + PyStrObject.data]   ; piece start ptr
    mov r8, r12
    add r8, [rbp - SPI_LEN]             ; end ptr
    mov [rbp - SPI_END], r8
.spi_u1_piece:
    cmp qword [rbp - SPI_MAX], 0
    je .spi_u1_rem
    mov r13, r12                        ; scan ptr
    xor r14d, r14d                      ; cp_count = 0
.spi_u1_scan:
    cmp r13, r8
    jae .spi_u1_eof
    movzx eax, byte [r13]
    cmp al, r9b
    je .spi_u1_hit
    inc r14
    cmp al, 0xC0
    jb .spi_u1_s1
    cmp al, 0xE0
    jb .spi_u1_s2
    cmp al, 0xF0
    jb .spi_u1_s3
    cmp al, 0xF8
    jae .spi_u1_s1
    ; 4-byte lead
    lea rcx, [r13 + 1]
    cmp rcx, r8
    jae .spi_u1_trunc
    cmp byte [r13 + 1], -65
    jg .spi_u1_s1
    lea rcx, [r13 + 2]
    cmp rcx, r8
    jae .spi_u1_trunc
    cmp byte [r13 + 2], -65
    jg .spi_u1_adv2
    lea rcx, [r13 + 3]
    cmp rcx, r8
    jae .spi_u1_trunc
    cmp byte [r13 + 3], -65
    jg .spi_u1_adv3
    add r13, 4
    jmp .spi_u1_scan
.spi_u1_s3:
    lea rcx, [r13 + 1]
    cmp rcx, r8
    jae .spi_u1_trunc
    cmp byte [r13 + 1], -65
    jg .spi_u1_s1
    lea rcx, [r13 + 2]
    cmp rcx, r8
    jae .spi_u1_trunc
    cmp byte [r13 + 2], -65
    jg .spi_u1_adv2
.spi_u1_adv3:
    add r13, 3
    jmp .spi_u1_scan
.spi_u1_s2:
    lea rcx, [r13 + 1]
    cmp rcx, r8
    jae .spi_u1_trunc
    cmp byte [r13 + 1], -65
    jg .spi_u1_s1
.spi_u1_adv2:
    add r13, 2
    jmp .spi_u1_scan
.spi_u1_s1:
    inc r13
    jmp .spi_u1_scan
.spi_u1_trunc:
    mov r13, r8
.spi_u1_eof:
    mov rdi, r8
    sub rdi, r12
    mov rsi, r14
    call str_alloc_bytes
    mov rdx, [rbp - SPI_END]
    sub rdx, r12
    test rdx, rdx
    jz .spi_u1_eof_app
    push rax
    sub rsp, 8
    lea rdi, [rax + PyStrObject.data]
    mov rsi, r12
    call ap_memcpy
    add rsp, 8
    pop rax
.spi_u1_eof_app:
    mov rdi, [rbp - SPI_LIST]
    mov rsi, rax
    extern list_append_own
    call list_append_own
    ERR_M1 .spi_append_failed
    jmp .spi_done

.spi_u1_hit:
    mov rdi, r13
    sub rdi, r12
    cmp rdi, 1
    je .spi_u1_hit_one
    cmp rdi, 2
    jbe .spi_u1_hit_short
    mov rsi, r14
    call str_alloc_bytes
    mov rdx, r13
    sub rdx, r12
    test rdx, rdx
    jz .spi_u1_hit_app
    cmp rdx, 16
    ja .spi_u1_hit_memcpy
    lea rdi, [rax + PyStrObject.data]
    xor ecx, ecx
.spi_u1_hit_copy:
    mov r10b, [r12 + rcx]
    mov [rdi + rcx], r10b
    inc rcx
    cmp rcx, rdx
    jb .spi_u1_hit_copy
    jmp .spi_u1_hit_app
.spi_u1_hit_memcpy:
    push rax
    sub rsp, 8
    lea rdi, [rax + PyStrObject.data]
    mov rsi, r12
    call ap_memcpy
    add rsp, 8
    pop rax
    jmp .spi_u1_hit_app
.spi_u1_hit_short:                  ; none, or perhaps one of two bytes
    mov rsi, rdi
    mov rdi, r12
    call str_new
    jmp .spi_u1_hit_app
.spi_u1_hit_one:
    movzx eax, byte [r12]
    shl eax, 6                      ; * STR_CHAR_STRIDE
    lea rcx, [rel str_char_table]
    add rax, rcx
.spi_u1_hit_app:
    mov rdi, [rbp - SPI_LIST]
    mov rsi, rax
    call list_append_own
    ERR_M1 .spi_append_failed
    lea r12, [r13 + 1]
    mov r8, [rbp - SPI_END]
    mov rax, [rbp - SPI_SEP]
    movzx r9d, byte [rax]
    cmp qword [rbp - SPI_MAX], 0
    jl .spi_u1_piece
    dec qword [rbp - SPI_MAX]
    jmp .spi_u1_piece

.spi_u1_rem:
    mov rdi, r12
    mov rsi, r8
    sub rsi, r12
    call .spi_emit
    jmp .spi_done

.spi_sep_start:
    xor r12d, r12d                  ; start of the current piece
.spi_sep_loop:
    cmp qword [rbp - SPI_MAX], 0
    je .spi_sep_tail
.spi_sep_scan:
    ; One search per PIECE.  This was an ap_memcmp call for every byte offset
    ; of the haystack: a call, with a primitive's fixed startup, to compare
    ; bytes that almost never match.  ap_memfind scans for the separator's
    ; first byte eight at a time and only compares the rest on a candidate.
    lea rdi, [rbx + PyStrObject.data]
    add rdi, r12
    mov rsi, [rbp - SPI_LEN]
    sub rsi, r12
    mov rdx, [rbp - SPI_SEP]
    mov rcx, [rbp - SPI_SEPLEN]
    call ap_memfind
    test rax, rax
    jz .spi_sep_tail
    lea rcx, [rbx + PyStrObject.data]
    sub rax, rcx
    mov r13, rax                    ; byte offset of the separator

.spi_sep_hit:
    mov r14, r13
    sub r14, r12                    ; piece length
    lea rdi, [rbx + PyStrObject.data]
    add rdi, r12
    mov rsi, r14
    call .spi_emit
    mov r12, r13
    add r12, [rbp - SPI_SEPLEN]
    cmp qword [rbp - SPI_MAX], 0
    jl .spi_sep_loop
    dec qword [rbp - SPI_MAX]
    jmp .spi_sep_loop

.spi_sep_tail:
    mov r14, [rbp - SPI_LEN]
    sub r14, r12
    lea rdi, [rbx + PyStrObject.data]
    add rdi, r12
    mov rsi, r14
    call .spi_emit
    jmp .spi_done

    ; ---- explicit separator, scanning from the right ----------------------
.spi_sep_right:
    mov r12, [rbp - SPI_LEN]        ; end of the current piece, exclusive
.spi_sepr_loop:
    cmp qword [rbp - SPI_MAX], 0
    je .spi_sepr_tail
    mov r13, r12
    sub r13, [rbp - SPI_SEPLEN]
.spi_sepr_scan:
    ; One search per PIECE via ap_memrfind over the unsplit prefix, matching
    ; the forward path above.
    test r13, r13
    js .spi_sepr_tail
    lea rdi, [rbx + PyStrObject.data]
    mov rsi, r12                    ; only what is still unsplit
    mov rdx, [rbp - SPI_SEP]
    mov rcx, [rbp - SPI_SEPLEN]
    call ap_memrfind
    test rax, rax
    jz .spi_sepr_tail
    lea rcx, [rbx + PyStrObject.data]
    sub rax, rcx
    mov r13, rax                    ; byte offset of the separator

.spi_sepr_hit:
    mov r14, r13
    add r14, [rbp - SPI_SEPLEN]
    mov rsi, r12
    sub rsi, r14                    ; piece length
    lea rdi, [rbx + PyStrObject.data]
    add rdi, r14
    call .spi_emit
    mov r12, r13
    cmp qword [rbp - SPI_MAX], 0
    jl .spi_sepr_loop
    dec qword [rbp - SPI_MAX]
    jmp .spi_sepr_loop

.spi_sepr_tail:
    lea rdi, [rbx + PyStrObject.data]
    mov rsi, r12
    call .spi_emit
    jmp .spi_done

    ; ---- whitespace --------------------------------------------------------
.spi_whitespace:
    cmp qword [rbp - SPI_RIGHT], 0
    jne .spi_ws_right
    xor r12d, r12d
    cmp qword [rbp - SPI_ASCII], 0
    je .spi_ws_loop

    ; Fast ASCII whitespace split: inline str_ws_class lookup (no per-byte call).
    lea r14, [rel str_ws_class]
    mov r10, [rbp - SPI_LEN]
.spi_ws_ascii_loop:
    cmp r12, r10
    jge .spi_done
    movzx eax, byte [rbx + PyStrObject.data + r12]
    cmp byte [r14 + rax], 0
    je .spi_ws_ascii_piece
    inc r12
    jmp .spi_ws_ascii_loop
.spi_ws_ascii_piece:
    cmp qword [rbp - SPI_MAX], 0
    jne .spi_ws_ascii_scan
    mov r13, r10
    jmp .spi_ws_emit_last
.spi_ws_ascii_scan:
    mov r13, r12
.spi_ws_ascii_end:
    inc r13
    cmp r13, r10
    jge .spi_ws_ascii_emit
    movzx eax, byte [rbx + PyStrObject.data + r13]
    cmp byte [r14 + rax], 0
    je .spi_ws_ascii_end
.spi_ws_ascii_emit:
    mov rsi, r13
    sub rsi, r12
    lea rdi, [rbx + PyStrObject.data]
    add rdi, r12
    call .spi_emit
    mov r12, r13
    mov r10, [rbp - SPI_LEN]
    cmp qword [rbp - SPI_MAX], 0
    jl .spi_ws_ascii_loop
    dec qword [rbp - SPI_MAX]
    jmp .spi_ws_ascii_loop

.spi_ws_loop:
    ; skip leading whitespace
    cmp r12, [rbp - SPI_LEN]
    jge .spi_done
    lea rdi, [rbx + PyStrObject.data]
    mov rsi, r12
    call str_ws_at
    test eax, eax
    jz .spi_ws_piece
    add r12, rcx
    jmp .spi_ws_loop

.spi_ws_piece:
    cmp qword [rbp - SPI_MAX], 0
    jne .spi_ws_scan
    ; Out of splits: the rest is one piece, *including* its trailing
    ; whitespace.  CPython skips only the whitespace before the remainder --
    ; ' a b '.split(None, 1) is ['a', 'b '], not ['a', 'b'].
    mov r13, [rbp - SPI_LEN]
.spi_ws_emit_last:
    mov rsi, r13
    sub rsi, r12
    lea rdi, [rbx + PyStrObject.data]
    add rdi, r12
    call .spi_emit
    jmp .spi_done

.spi_ws_scan:
    mov r13, r12
.spi_ws_find_end:
    cmp r13, [rbp - SPI_LEN]
    jge .spi_ws_emit
    lea rdi, [rbx + PyStrObject.data]
    mov rsi, r13
    call str_ws_at
    test eax, eax
    jnz .spi_ws_emit
    add r13, rcx
    jmp .spi_ws_find_end
.spi_ws_emit:
    mov rsi, r13
    sub rsi, r12
    lea rdi, [rbx + PyStrObject.data]
    add rdi, r12
    call .spi_emit
    mov r12, r13
    cmp qword [rbp - SPI_MAX], 0
    jl .spi_ws_loop
    dec qword [rbp - SPI_MAX]
    jmp .spi_ws_loop

.spi_ws_right:
    ; rsplit() with no separator: same pieces, but maxsplit counts from the
    ; right, so collect from the right and prepend.
    mov r12, [rbp - SPI_LEN]
.spi_wsr_loop:
    ; skip trailing whitespace
    test r12, r12
    jle .spi_done
    lea rdi, [rbx + PyStrObject.data]
    mov rsi, r12
    call str_ws_before          ; eax = whitespace?, rcx = where it starts
    test eax, eax
    jz .spi_wsr_piece
    mov r12, rcx
    jmp .spi_wsr_loop

.spi_wsr_piece:
    cmp qword [rbp - SPI_MAX], 0
    jne .spi_wsr_scan
    ; Likewise from the other end: ' a b '.rsplit(None, 1) is [' a', 'b'].
    xor r13d, r13d
.spi_wsr_emit_last:
    mov rsi, r12
    sub rsi, r13
    lea rdi, [rbx + PyStrObject.data]
    add rdi, r13
    call .spi_emit
    jmp .spi_done

.spi_wsr_scan:
    mov r13, r12
.spi_wsr_find:
    test r13, r13
    jle .spi_wsr_emit
    lea rdi, [rbx + PyStrObject.data]
    mov rsi, r13
    call str_ws_before
    test eax, eax
    jnz .spi_wsr_emit
    mov r13, rcx
    jmp .spi_wsr_find
.spi_wsr_emit:
    mov rsi, r12
    sub rsi, r13
    lea rdi, [rbx + PyStrObject.data]
    add rdi, r13
    call .spi_emit
    mov r12, r13
    cmp qword [rbp - SPI_MAX], 0
    jl .spi_wsr_loop
    dec qword [rbp - SPI_MAX]
    jmp .spi_wsr_loop

.spi_done:
    cmp qword [rbp - SPI_RIGHT], 0
    je .spi_out
    mov rax, [rbp - SPI_LIST]   ; the pieces came last first
    mov rdi, [rax + PyListObject.ob_item]
    mov rsi, [rax + PyListObject.ob_size]
    extern list_reverse_values
    call list_reverse_values
.spi_out:
    mov rax, [rbp - SPI_LIST]
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.spi_empty_sep:
    SET_EXC exc_ValueError_type, "empty separator"
    jmp .spi_fail

.spi_type_error:
    mov rsi, rax
    CSTRING rdi, `must be str or None, not \x01`
    call set_type_error_with_name
.spi_fail:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

;; Append a piece (rdi = data, rsi = length) to the result list.
;; A piece, as a new str.  rdi = its bytes, rsi = its length.
.spi_piece:
    cmp rsi, 2
    jbe .spi_piece_short
    cmp qword [rbp - SPI_ASCII], 0
    je .spi_piece_general
    ; This is reached by `call`, so rsp is 8 past aligned on entry and the
    ; push counts below are ODD where a function's would be even.
    push rdi                    ; source
    push rsi                    ; length
    push rsi                    ; pad
    mov rdi, rsi                ; bytes and code points are the same number
    call str_alloc_bytes
    pop rdx                     ; pad
    pop rdx                     ; length
    pop rsi                     ; source
    push rax
    lea rdi, [rax + PyStrObject.data]
    call ap_memcpy
    pop rax
    ret
.spi_piece_short:
    jmp str_new
.spi_piece_general:
    jmp str_new_heap

.spi_emit:
    push r12
    push r13
    sub rsp, 8                  ; aligned, the return address included
    call .spi_piece
    mov rdi, [rbp - SPI_LIST]
    mov rsi, rax
    call list_append_own
    ERR_M1 .spi_append_failed
    add rsp, 8
    pop r13
    pop r12
    ret

.spi_append_failed:
    lea rsp, [rbp - SPI_FRAME - 32]
    mov rdi, [rbp - SPI_LIST]
    call obj_decref
    jmp .spi_fail
END_FUNC str_split_impl

;; str_method_split(rdi = args, rsi = nargs) -> rax = list Value, or 0 on error
DEF_FUNC_BARE str_method_split
    xor edx, edx                ; scan from the left
    jmp str_split_impl
END_FUNC str_method_split


;; ============================================================================
;; fmtbuf_append(rdi = &{buf, used, cap}, rsi = data, rdx = length) -> void
;; ============================================================================
DEF_FUNC_LOCAL fmtbuf_append, 8            ; 3 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test r13, r13
    jz .fa_done
    mov rax, [rbx + 8]
    add rax, r13
    cmp rax, [rbx + 16]
    jbe .fa_room
.fa_grow:
    mov rcx, [rbx + 16]
    shl rcx, 1
    cmp rcx, rax
    jae .fa_have_cap
    mov rcx, rax
.fa_have_cap:
    mov [rbx + 16], rcx
    mov rdi, [rbx]
    mov rsi, rcx
    call ap_realloc
    mov [rbx], rax
.fa_room:
    mov rdi, [rbx]
    add rdi, [rbx + 8]
    mov rsi, r12
    mov rdx, r13
    call ap_memcpy
    add [rbx + 8], r13
.fa_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC fmtbuf_append

;; ============================================================================
;; str_method_format(args, nargs) -> new formatted string
;;
;; Parses replacement fields ({}, {N}, {name}, .attr/[key] chains, !r/!s/!a
;; conversions, and :spec including nested fields) and formats via __format__.
;; Fails: 0
;; ============================================================================
DEF_FUNC str_method_format
    ; Keyword arguments arrive as trailing values with their names in
    ; kw_names_pending; clear it so a nested call cannot see ours.
    mov rdx, [gs:ThreadState.kw_names_pending]
    test rdx, rdx
    jz .smf_no_kw
    mov rcx, [rdx + PyTupleObject.ob_size]
    sub rsi, rcx
    mov qword [gs:ThreadState.kw_names_pending], 0
.smf_no_kw:
    dec rsi                     ; drop self -> positional arg count (>= 0)
    call str_format_core        ; err: 0 propagated directly to caller
    leave
    ret
END_FUNC str_method_format

;; ============================================================================
;; str_format_core(rdi = args, rsi = npos (>= 0 for format, -1 for format_map),
;;                 rdx = kw_names tuple or 0) -> rax = new formatted string
;; Fails: 0
;; ============================================================================
SF_STATE  equ 24            ; {buf, used, cap} as three consecutive qwords
SF_ARGS   equ 32
SF_NPOS   equ 40
SF_AUTO   equ 48
SF_KWN    equ 56            ; the kw_names tuple, or 0
SF_FSTART equ 64
SF_FEND   equ 72
SF_CONV   equ 80
SF_SSTART equ 88
SF_SEND   equ 96
SF_VALUE  equ 104
SF_SPEC   equ 112           ; the spec str, owned, while the field is formatted
SF_FRAME  equ 120           ; + 5 pushes = 160, 16-aligned
DEF_FUNC_LOCAL str_format_core, SF_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov [rbp - SF_ARGS], rdi
    mov [rbp - SF_NPOS], rsi
    mov [rbp - SF_KWN], rdx
    mov rbx, rdi

    mov rax, [rbx]
    lea r12, [rax + PyStrObject.data]
    mov r13, [rax + PyStrObject.ob_size]

    lea rdi, [r13 + 64]
    call ap_malloc
    mov [rbp - SF_STATE], rax
    mov qword [rbp - SF_STATE + 8], 0
    lea rax, [r13 + 64]
    mov [rbp - SF_STATE + 16], rax

    xor r15d, r15d              ; cursor
    mov qword [rbp - SF_AUTO], -1  ; -1=unset, >=0=auto next, -2=manual

.fm_loop:
    cmp r15, r13
    jge .fm_done
    movzx eax, byte [r12 + r15]
    cmp al, '{'
    je .fm_open
    cmp al, '}'
    je .fm_close
.fm_literal:
    lea rdi, [rbp - SF_STATE]
    lea rsi, [r12 + r15]
    mov edx, 1
    call fmtbuf_append
    inc r15
    jmp .fm_loop

.fm_close:
    ; "}}" is a literal brace; a lone one is an error, as in CPython.
    lea rcx, [r15 + 1]
    cmp rcx, r13
    jge .fm_lone_brace
    cmp byte [r12 + rcx], '}'
    jne .fm_lone_brace
    lea rdi, [rbp - SF_STATE]
    lea rsi, [r12 + r15]
    mov edx, 1
    call fmtbuf_append
    add r15, 2
    jmp .fm_loop

.fm_open:
    lea rcx, [r15 + 1]
    cmp rcx, r13
    jge .fm_unterminated
    cmp byte [r12 + rcx], '{'
    jne .fm_field
    lea rdi, [rbp - SF_STATE]
    lea rsi, [r12 + r15]
    mov edx, 1
    call fmtbuf_append
    add r15, 2
    jmp .fm_loop

.fm_field:
    inc r15
    mov [rbp - SF_FSTART], r15
    mov qword [rbp - SF_CONV], 0
    mov qword [rbp - SF_SSTART], 0
    mov qword [rbp - SF_SEND], 0
    xor r14d, r14d              ; bracket depth
.fm_scan_field:
    cmp r15, r13
    jge .fm_unterminated
    movzx eax, byte [r12 + r15]
    cmp al, '['
    jne .fm_scan_not_open
    mov r14d, 1                 ; inside [...] until the first ']' (brackets do not nest)
    jmp .fm_scan_next
.fm_scan_not_open:
    cmp al, ']'
    jne .fm_scan_check_end
    xor r14d, r14d
    jmp .fm_scan_next
.fm_scan_check_end:
    test r14, r14
    jnz .fm_scan_next
    cmp al, '!'
    je .fm_field_end
    cmp al, ':'
    je .fm_field_end
    cmp al, '}'
    je .fm_field_end
    cmp al, '{'
    je .fm_unexpected_brace
.fm_scan_next:
    inc r15
    jmp .fm_scan_field

.fm_field_end:
    mov [rbp - SF_FEND], r15
    movzx eax, byte [r12 + r15]
    cmp al, '!'
    jne .fm_after_conv
    inc r15
    cmp r15, r13
    jge .fm_unterminated
    movzx eax, byte [r12 + r15]
    mov [rbp - SF_CONV], rax
    inc r15
.fm_after_conv:
    cmp r15, r13
    jge .fm_unterminated
    movzx eax, byte [r12 + r15]
    cmp al, ':'
    jne .fm_after_spec
    inc r15
    mov [rbp - SF_SSTART], r15
    xor r14d, r14d
.fm_scan_spec:
    cmp r15, r13
    jge .fm_unterminated
    movzx eax, byte [r12 + r15]
    cmp al, '{'
    jne .fm_spec_not_open
    inc r14
    jmp .fm_spec_next
.fm_spec_not_open:
    cmp al, '}'
    jne .fm_spec_next
    test r14, r14
    jz .fm_spec_end
    dec r14
.fm_spec_next:
    inc r15
    jmp .fm_scan_spec
.fm_spec_end:
    mov [rbp - SF_SEND], r15
.fm_after_spec:
    cmp r15, r13
    jge .fm_unterminated
    cmp byte [r12 + r15], '}'
    jne .fm_unterminated
    inc r15                     ; past the closing brace

    mov rdi, [rbp - SF_ARGS]
    mov rsi, [rbp - SF_NPOS]
    mov rdx, [rbp - SF_KWN]
    mov rcx, r12
    add rcx, [rbp - SF_FSTART]
    mov r8, [rbp - SF_FEND]
    sub r8, [rbp - SF_FSTART]
    lea r9, [rbp - SF_AUTO]
    call fm_resolve_full
    ERR_NULL .fm_fail
    mov [rbp - SF_VALUE], rax

    ; !r -> repr, !a -> ascii, !s -> str.
    mov rcx, [rbp - SF_CONV]
    test rcx, rcx
    jz .fm_no_conv
    cmp rcx, 'r'
    je .fm_conv_repr
    cmp rcx, 'a'
    je .fm_conv_ascii
    cmp rcx, 's'
    jne .fm_bad_conv
    mov rdi, [rbp - SF_VALUE]
    call obj_str                ; err: 0 checked at shared join label
    jmp .fm_conv_done
.fm_conv_ascii:
    sub rsp, 16
    mov rax, [rbp - SF_VALUE]
    mov [rsp], rax
    mov rdi, rsp
    mov esi, 1
    extern builtin_ascii_fn
    call builtin_ascii_fn       ; err: 0 checked at shared join label
    add rsp, 16
    jmp .fm_conv_done
.fm_conv_repr:
    mov rdi, [rbp - SF_VALUE]
    call obj_repr               ; err: 0 checked below
.fm_conv_done:
    mov r14, rax
    mov rdi, [rbp - SF_VALUE]
    DECREF_V rdi, rcx
    mov [rbp - SF_VALUE], r14
    test r14, r14
    jz .fm_fail                 ; the conversion raised
    jmp .fm_no_conv
.fm_bad_conv:
    mov rdi, [rbp - SF_VALUE]
    DECREF_V rdi, rcx
    TS_LEA rdi, ts_errbuf
    CSTRING rsi, "Unknown conversion specifier "
    call rbt_append_cstr
    mov cl, byte [rbp - SF_CONV]
    mov [rax], cl
    mov byte [rax + 1], 0
    lea rdi, [rel exc_ValueError_type]
    TS_LEA rsi, ts_errbuf
    call set_exception
    jmp .fm_fail
.fm_no_conv:

    ; The spec, as a str, handed to the formatter f-strings use.
    mov rcx, [rbp - SF_SEND]
    sub rcx, [rbp - SF_SSTART]
    jle .fm_plain_str
    mov rdi, r12
    add rdi, [rbp - SF_SSTART]
    mov rsi, rcx
    call str_new_heap
    mov [rbp - SF_SPEC], rax
    ; A spec can hold fields of its own -- "{:{}}" and "{:>{width}}" -- and
    ; they are formatted with the same arguments before the spec is applied.
    ; The scanner already counts braces to find the end of the spec; nothing
    ; substituted them, so format_apply_spec was handed "{}" and rejected it.
    mov rdi, rax
    mov rsi, [rbp - SF_ARGS]
    mov rdx, [rbp - SF_NPOS]
    mov rcx, [rbp - SF_KWN]
    lea r8, [rbp - SF_AUTO]
    call fm_expand_spec
    ERR_PENDING .fm_fail_spec
    test rax, rax
    jz .fm_spec_plain
    mov rdi, [rbp - SF_SPEC]
    mov [rbp - SF_SPEC], rax    ; the expansion is what gets released
    call obj_decref
.fm_spec_plain:
    ; format(value, spec), not format_apply_spec: a class formats ITSELF
    ; through __format__, and this went straight to the spec machinery -- so
    ; "{:x}".format(obj) for a class with a __format__ of its own reported
    ; that the object could not be interpreted as an integer, and "{}" of it
    ; printed the default repr.  f-strings have always called the dunder;
    ; str.format is the same operation and now shares its funnel.
    sub rsp, 16                 ; the two-Value argument array
    mov rax, [rbp - SF_VALUE]
    mov [rsp], rax              ; args[0] = the value
    mov rax, [rbp - SF_SPEC]
    mov [rsp + 8], rax          ; args[1] = the spec
    mov rdi, rsp
    mov esi, 2
    extern builtin_format_fn
    call builtin_format_fn      ; err: .fm_fail, from .fm_have_text, spec released
    add rsp, 16
    mov r14, rax
    mov rdi, [rbp - SF_SPEC]
    call obj_decref
    jmp .fm_have_text

.fm_plain_str:
    sub rsp, 16                 ; the argument array, one Value and a pad
    mov rax, [rbp - SF_VALUE]
    mov [rsp], rax              ; args[0] = the value, and no spec
    mov rdi, rsp
    mov esi, 1
    call builtin_format_fn      ; err: .fm_fail, from .fm_have_text
    add rsp, 16
    mov r14, rax

.fm_have_text:
    mov rdi, [rbp - SF_VALUE]
    DECREF_V rdi, rcx
    test r14, r14
    jnz .fm_text_ok
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fm_fail                ; __format__ raised
    jmp .fm_loop
.fm_text_ok:
    lea rdi, [rbp - SF_STATE]
    lea rsi, [r14 + PyStrObject.data]
    mov rdx, [r14 + PyStrObject.ob_size]
    call fmtbuf_append
    mov rdi, r14
    call obj_decref
    jmp .fm_loop

.fm_lone_brace:
    SET_EXC exc_ValueError_type, "Single '}' encountered in format string"
    jmp .fm_fail

.fm_unexpected_brace:
    SET_EXC exc_ValueError_type, "unexpected '{' in field name"
    jmp .fm_fail
.fm_unterminated:
    SET_EXC exc_ValueError_type, "Single '{' encountered in format string"
    jmp .fm_fail

.fm_fail_spec:
    mov rdi, [rbp - SF_SPEC]    ; the spec str
    call obj_decref
    mov rdi, [rbp - SF_VALUE]
    DECREF_V rdi, rcx
.fm_fail:
    mov rdi, [rbp - SF_STATE]   ; the output buffer
    call ap_free
    RET_NULL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.fm_done:
    ; Reuse exact str self or args[1] when formatted output is byte-identical
    mov r12, [rbp - SF_STATE]
    mov r13, [rbp - SF_STATE + 8]
    mov r15, [rbx]              ; self
    IS_OBJ_TYPE r15, str_type
    jne .fm_chk_arg0
    cmp [r15 + PyStrObject.ob_size], r13
    jne .fm_chk_arg0
    test r13, r13
    jz .fm_reuse_r15
    mov rdi, r12
    lea rsi, [r15 + PyStrObject.data]
    mov rdx, r13
    call ap_memcmp
    test eax, eax
    jz .fm_reuse_r15
.fm_chk_arg0:
    cmp qword [rbp - SF_NPOS], 1
    jl .fm_alloc_res
    mov r15, [rbx + ARG1]          ; args[1]
    V_TEST_PTR r15, rax
    ja .fm_alloc_res
    IS_OBJ_TYPE r15, str_type
    jne .fm_alloc_res
    cmp [r15 + PyStrObject.ob_size], r13
    jne .fm_alloc_res
    test r13, r13
    jz .fm_reuse_r15
    mov rdi, r12
    lea rsi, [r15 + PyStrObject.data]
    mov rdx, r13
    call ap_memcmp
    test eax, eax
    jnz .fm_alloc_res
.fm_reuse_r15:
    INCREF r15
    mov r14, r15
    jmp .fm_free_ret
.fm_alloc_res:
    mov rdi, r12
    mov rsi, r13
    call str_new_heap
    mov r14, rax
.fm_free_ret:
    mov rdi, [rbp - SF_STATE]
    call ap_free
    mov rax, r14
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC str_format_core

;; ============================================================================
;; fm_resolve_field(rdi = args, rsi = npos, rdx = kw_names or 0,
;;                  rcx = field bytes, r8 = field length, r9 = &auto counter)
;;   -> rax = the argument the field names, a new reference
;; Empty means the next positional, all digits an explicit one, anything else
;; a keyword.
;; Fails: 0
;; ============================================================================
RF_ARGS  equ 8
RF_NPOS  equ 16
RF_KWN   equ 24
RF_NAME  equ 32
RF_LEN   equ 40
RF_AUTO  equ 48
RF_FRAME equ 64             ; + 2 pushes = 80
DEF_FUNC_LOCAL fm_resolve_field, RF_FRAME
    push rbx
    push r12
    mov [rbp - RF_ARGS], rdi
    mov [rbp - RF_NPOS], rsi
    mov [rbp - RF_KWN], rdx
    mov [rbp - RF_NAME], rcx
    mov [rbp - RF_LEN], r8
    mov [rbp - RF_AUTO], r9

    cmp qword [rbp - RF_NPOS], 0
    jl .rf_mapping

    test r8, r8
    jz .rf_auto

    ; All digits?
    xor r12d, r12d              ; the parsed index
    xor ecx, ecx
.rf_digits:
    cmp rcx, [rbp - RF_LEN]
    jge .rf_manual_pos
    mov rdx, [rbp - RF_NAME]
    movzx eax, byte [rdx + rcx]
    cmp al, '0'
    jb .rf_keyword
    cmp al, '9'
    ja .rf_keyword
    imul r12, r12, 10
    jo .rf_huge_index
    sub eax, '0'
    add r12, rax
    jo .rf_huge_index
    inc rcx
    jmp .rf_digits
.rf_huge_index:
    SET_EXC exc_ValueError_type, "Too many decimal digits in format string"
    jmp .rf_fail

.rf_mapping:
    ; format_map() rejects empty and all-digit positional field names.
    test r8, r8
    jz .rf_map_positional
    xor ecx, ecx
.rf_map_digits:
    cmp rcx, r8
    jge .rf_map_positional
    mov rdx, [rbp - RF_NAME]
    movzx eax, byte [rdx + rcx]
    cmp al, '0'
    jb .rf_map_lookup
    cmp al, '9'
    ja .rf_map_lookup
    inc rcx
    jmp .rf_map_digits
.rf_map_positional:
    SET_EXC exc_ValueError_type, "Format string contains positional fields"
    jmp .rf_fail
.rf_map_lookup:
    mov rdi, [rbp - RF_NAME]
    mov rsi, [rbp - RF_LEN]
    call str_new_heap
    mov rbx, rax                ; key str (owned)
    mov rax, [rbp - RF_ARGS]
    mov rdi, [rax + ARG1]          ; mapping = args[1]
    mov rsi, rbx
    call fm_lookup
    mov r12, rax
    test r12, r12
    jnz .rf_map_done
    cmp qword [gs:ThreadState.current_exception], 0
    jne .rf_map_done
    mov rdi, rbx
    extern set_key_error
    call set_key_error          ; err: sets KeyError(key) and returns 0
.rf_map_done:
    mov rdi, rbx
    call obj_decref
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret

.rf_auto:
    mov rax, [rbp - RF_AUTO]
    mov r12, [rax]
    cmp r12, -2
    je .rf_switch_to_auto
    cmp r12, -1
    jne .rf_auto_go
    xor r12d, r12d
    mov qword [rax], 0
.rf_auto_go:
    inc qword [rax]
    jmp .rf_positional
.rf_manual_pos:
    mov rax, [rbp - RF_AUTO]
    cmp qword [rax], 0
    jge .rf_switch_to_manual
    mov qword [rax], -2
.rf_positional:
    cmp r12, [rbp - RF_NPOS]
    jge .rf_index_error
    mov rax, [rbp - RF_ARGS]
    lea rcx, [r12 + 1]          ; args[0] is self
    mov rax, [rax + rcx*8]
    INCREF_V rax, rcx
    pop r12
    pop rbx
    leave
    ret
.rf_switch_to_auto:
    SET_EXC exc_ValueError_type, \
        "cannot switch from manual field specification to automatic field numbering"
    jmp .rf_fail
.rf_switch_to_manual:
    SET_EXC exc_ValueError_type, \
        "cannot switch from automatic field numbering to manual field specification"
    jmp .rf_fail

.rf_keyword:
    mov rax, [rbp - RF_KWN]
    test rax, rax
    jz .rf_key_error
    mov rbx, [rax + PyTupleObject.ob_size]
    xor r12d, r12d
.rf_kw_scan:
    cmp r12, rbx
    jge .rf_key_error
    mov rax, [rbp - RF_KWN]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rdi, [rax + r12*8]
    add rdi, PyStrObject.data
    mov rsi, [rbp - RF_NAME]
    mov rdx, [rbp - RF_LEN]
    call fm_name_equals
    test eax, eax
    jnz .rf_kw_found
    inc r12
    jmp .rf_kw_scan
.rf_kw_found:
    ; The keyword values sit after the positional ones.
    mov rax, [rbp - RF_ARGS]
    mov rcx, [rbp - RF_NPOS]
    add rcx, r12
    inc rcx                     ; past self
    mov rax, [rax + rcx*8]
    INCREF_V rax, rcx
    pop r12
    pop rbx
    leave
    ret

.rf_index_error:
    SET_EXC exc_IndexError_type, "Replacement index out of range for positional args tuple"
    jmp .rf_fail
.rf_key_error:
    mov rdi, [rbp - RF_NAME]
    mov rsi, [rbp - RF_LEN]
    call str_new_heap
    mov rbx, rax
    mov rdi, rbx
    call set_key_error          ; err: sets KeyError(key) and returns 0
    mov rdi, rbx
    call obj_decref
.rf_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC fm_resolve_field

;; ============================================================================
;; fm_resolve_full(rdi = args, rsi = npos, rdx = kw_names or 0,
;;                 rcx = field bytes, r8 = field length, r9 = &auto counter)
;;   -> rax = the object the field names, a new reference
;;
;; The field id, then the `.name` and `[key]` suffixes CPython allows after it:
;; "{0.attr}", "{0[key]}", "{name.a[0].b}".  fm_resolve_field saw the whole
;; text as one name and raised KeyError for any of them; the scanner above
;; already counts bracket depth so that a ':' inside [] is not a spec, so the
;; text arrived here intact and unread.
;; Fails: 0
;; ============================================================================
FRF_ARGS  equ 8
FRF_NPOS  equ 16
FRF_KWN   equ 24
FRF_NAME  equ 32
FRF_LEN   equ 40
FRF_AUTO  equ 48
FRF_POS   equ 56
FRF_START equ 64
FRF_TMP   equ 72            ; a temporary held across a call
FRF_FRAME equ 80            ; + 2 pushes = 96, 16-aligned

extern exc_AttributeError_type
DEF_FUNC_LOCAL fm_resolve_full, FRF_FRAME
    push rbx
    push r12
    mov [rbp - FRF_ARGS], rdi
    mov [rbp - FRF_NPOS], rsi
    mov [rbp - FRF_KWN], rdx
    mov [rbp - FRF_NAME], rcx
    mov [rbp - FRF_LEN], r8
    mov [rbp - FRF_AUTO], r9

    ; The field id runs to the first '.' or '['.
    xor ecx, ecx
.frf_scan:
    cmp rcx, [rbp - FRF_LEN]
    jge .frf_base
    mov rdx, [rbp - FRF_NAME]
    movzx eax, byte [rdx + rcx]
    cmp al, '.'
    je .frf_base
    cmp al, '['
    je .frf_base
    inc rcx
    jmp .frf_scan
.frf_base:
    mov [rbp - FRF_POS], rcx
    mov rdi, [rbp - FRF_ARGS]
    mov rsi, [rbp - FRF_NPOS]
    mov rdx, [rbp - FRF_KWN]
    mov r8, rcx
    mov rcx, [rbp - FRF_NAME]
    mov r9, [rbp - FRF_AUTO]
    call fm_resolve_field
    ERR_NULL .frf_out

    ; The suffixes, if any, are the same walk format_map needs.
    mov rdi, rax
    mov rsi, [rbp - FRF_NAME]
    mov rdx, [rbp - FRF_LEN]
    mov rcx, [rbp - FRF_POS]
    call fm_apply_suffix        ; err: its 0 is this function's own
.frf_out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC fm_resolve_full

;; ============================================================================
;; fm_apply_suffix(rdi = the object so far (owned), rsi = field bytes,
;;                 rdx = field length, rcx = where the suffixes start)
;;   -> rax = the object the chain names, a new reference
;;
;; ".name" and "[key]", repeated: "{0.a[1].b}".  Shared by format() and
;; format_map(), which parse the field id differently and the suffix the same.
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL fm_apply_suffix, FRF_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - FRF_NAME], rsi
    mov [rbp - FRF_LEN], rdx
    mov [rbp - FRF_POS], rcx

.frf_suffix:
    mov rcx, [rbp - FRF_POS]
    cmp rcx, [rbp - FRF_LEN]
    jge .frf_done
    mov rdx, [rbp - FRF_NAME]
    movzx eax, byte [rdx + rcx]
    inc rcx
    mov [rbp - FRF_POS], rcx
    cmp al, '.'
    je .frf_attr
    cmp al, '['
    je .frf_item
    SET_EXC exc_ValueError_type, "Only '.' or '[' may follow ']' in format field specifier"
    jmp .frf_fail

.frf_attr:
    mov rax, [rbp - FRF_POS]
    mov [rbp - FRF_START], rax
.frf_attr_scan:
    mov rcx, [rbp - FRF_POS]
    cmp rcx, [rbp - FRF_LEN]
    jge .frf_attr_end
    mov rdx, [rbp - FRF_NAME]
    movzx eax, byte [rdx + rcx]
    cmp al, '.'
    je .frf_attr_end
    cmp al, '['
    je .frf_attr_end
    inc qword [rbp - FRF_POS]
    jmp .frf_attr_scan
.frf_attr_end:
    mov rsi, [rbp - FRF_POS]
    sub rsi, [rbp - FRF_START]
    test rsi, rsi
    jz .frf_empty_attr
    mov rdi, [rbp - FRF_NAME]
    add rdi, [rbp - FRF_START]
    call str_new_heap
    mov r12, rax
    mov rdi, rbx
    mov rsi, r12
    extern obj_getattr_opt
    call obj_getattr_opt        ; err: .frf_no_attr preserves non-AttributeError
    mov [rbp - FRF_TMP], rax
    mov rdi, r12
    call obj_decref
    mov rax, [rbp - FRF_TMP]
    test rax, rax
    jz .frf_no_attr
    xchg rbx, rax               ; the new object where a release cannot
    DECREF_V rax, rcx           ; reach it: the old one may be a temporary
    jmp .frf_suffix

.frf_item:
    mov rax, [rbp - FRF_POS]
    mov [rbp - FRF_START], rax
.frf_item_scan:
    mov rcx, [rbp - FRF_POS]
    cmp rcx, [rbp - FRF_LEN]
    jge .frf_bad_item
    mov rdx, [rbp - FRF_NAME]
    movzx eax, byte [rdx + rcx]
    cmp al, ']'
    je .frf_item_end
    inc qword [rbp - FRF_POS]
    jmp .frf_item_scan
.frf_item_end:
    ; All digits is an integer key, anything else a string one -- CPython's
    ; rule, which is why "{0[key]}" needs no quotes.
    mov rcx, [rbp - FRF_START]
    mov r12, [rbp - FRF_POS]
    cmp rcx, r12
    je .frf_key_str
    xor r8d, r8d                ; the parsed index
.frf_key_digits:
    cmp rcx, r12
    jge .frf_key_int
    mov rdx, [rbp - FRF_NAME]
    movzx eax, byte [rdx + rcx]
    cmp al, '0'
    jb .frf_key_str
    cmp al, '9'
    ja .frf_key_str
    imul r8, r8, 10
    jo .frf_key_overflow
    sub eax, '0'
    add r8, rax
    jo .frf_key_overflow
    inc rcx
    jmp .frf_key_digits
.frf_key_int:
    mov rdi, r8
    call val_from_i64
    mov r12, rax
    jmp .frf_have_key
.frf_key_str:
    mov rdi, [rbp - FRF_NAME]
    add rdi, [rbp - FRF_START]
    mov rsi, [rbp - FRF_POS]
    sub rsi, [rbp - FRF_START]
    call str_new_heap
    mov r12, rax
.frf_have_key:
    inc qword [rbp - FRF_POS]   ; past the ']'
    mov rdi, rbx
    mov rsi, r12
    call fm_subscript
    mov [rbp - FRF_TMP], rax
    DECREF_V r12, rcx
    mov rax, [rbp - FRF_TMP]
    cmp rax, -1
    je .frf_not_subscriptable
    test rax, rax
    jz .frf_item_miss
    xchg rbx, rax               ; the new object where a release cannot
    DECREF_V rax, rcx           ; reach it: the old one may be a temporary
    jmp .frf_suffix

.frf_done:
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.frf_key_overflow:
    SET_EXC exc_ValueError_type, "Too many decimal digits in format string"
    jmp .frf_fail
.frf_empty_attr:
    SET_EXC exc_ValueError_type, "Empty attribute in format string"
    jmp .frf_fail
.frf_no_attr:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .frf_fail
    SET_EXC exc_AttributeError_type, "no such attribute in a format field"
    jmp .frf_fail
.frf_not_subscriptable:
    SET_EXC exc_TypeError_type, "object is not subscriptable"
    jmp .frf_fail
.frf_item_miss:                 ; no such item -- or __getitem__ raised, and that stands
    cmp qword [gs:ThreadState.current_exception], 0
    jne .frf_fail
.frf_bad_item:
    SET_EXC exc_KeyError_type, "no such item in a format field"
.frf_fail:
    DECREF_V rbx, rcx           ; the object so far, which this owned
.frf_fail_out:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC fm_apply_suffix

;; ============================================================================
;; fm_subscript(rdi = the object, rsi = the key Value) -> rax = Value, or 0
;; A "{0[k]}" lookup: the mapping protocol when the object has one, and
;; nothing otherwise.
;; ============================================================================
DEF_FUNC_LOCAL fm_subscript
    V_TEST_PTR rdi, rax
    ja .fms_no_protocol
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .fms_no_protocol
    mov rax, [rax + PyMappingMethods.mp_subscript]
    test rax, rax
    jz .fms_no_protocol
    call rax                    ; 0 with the exception pending when __getitem__
    leave                       ; raised: the caller tells that from a miss
    ret
.fms_no_protocol:
    ; -1, not 0: "this object cannot be subscripted at all" is a TypeError in
    ; CPython and "no such key" is a KeyError.
    mov rax, -1
    leave
    ret
END_FUNC fm_subscript

;; ============================================================================
;; fm_expand_spec(rdi = the spec str, rsi = args, rdx = npos, rcx = kw_names,
;;                r8 = &auto counter) -> rax = a new str, or 0 when the spec
;; holds no fields at all and can be used as it stands.
;;
;; "{:{}}" and "{:>{width}}": the spec is itself a format string, formatted
;; with the same arguments one level down.
;; Fails: 0?
;; ============================================================================
FES_SPEC  equ 8
FES_ARGS  equ 16
FES_NPOS  equ 24
FES_KWN   equ 32
FES_AUTO  equ 40
FES_POS   equ 48
FES_START equ 56
FES_STATE equ 80            ; {buf, used, cap} for fmtbuf_append
FES_VAL   equ 88            ; a nested field's value, owned, while it is formatted
FES_NSPEC equ 96            ; its spec str, owned; the result str at the end
FES_FRAME equ 96            ; + 2 pushes = 112, 16-aligned

DEF_FUNC_LOCAL fm_expand_spec, FES_FRAME
    push rbx
    push r12
    mov [rbp - FES_SPEC], rdi
    mov [rbp - FES_ARGS], rsi
    mov [rbp - FES_NPOS], rdx
    mov [rbp - FES_KWN], rcx
    mov [rbp - FES_AUTO], r8

    ; Nothing to do unless there is a brace.
    mov rbx, rdi
    mov r12, [rbx + PyStrObject.ob_size]
    xor ecx, ecx
.fes_look:
    cmp rcx, r12
    jge .fes_nothing
    cmp byte [rbx + PyStrObject.data + rcx], '{'
    je .fes_build
    inc rcx
    jmp .fes_look
.fes_nothing:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.fes_build:
    mov qword [rbp - FES_STATE], 0
    mov qword [rbp - FES_STATE + 8], 0
    mov qword [rbp - FES_STATE + 16], 0
    mov qword [rbp - FES_POS], 0
.fes_loop:
    mov rcx, [rbp - FES_POS]
    cmp rcx, r12
    jge .fes_finish
    movzx eax, byte [rbx + PyStrObject.data + rcx]
    cmp al, '{'
    je .fes_field
    inc qword [rbp - FES_POS]
    lea rdi, [rbp - FES_STATE]
    lea rsi, [rbx + PyStrObject.data + rcx]
    mov edx, 1
    call fmtbuf_append
    jmp .fes_loop

.fes_field:
    inc rcx
    mov [rbp - FES_START], rcx
    mov rdx, -1                 ; offset of ':' inside nested field, or -1
.fes_field_scan:
    cmp rcx, r12
    jge .fes_unterminated
    movzx eax, byte [rbx + PyStrObject.data + rcx]
    cmp al, '}'
    je .fes_field_end
    cmp al, '{'
    je .fes_max_recursion
    cmp al, ':'
    jne .fes_scan_next
    cmp rdx, -1
    jne .fes_scan_next
    mov rdx, rcx
.fes_scan_next:
    inc rcx
    jmp .fes_field_scan
.fes_field_end:
    mov [rbp - FES_POS], rcx
    push rdx                    ; save colon position (rsp 8-off)
    sub rsp, 8                  ; 16-aligned
    mov r8, rcx
    cmp rdx, -1
    cmovne r8, rdx
    sub r8, [rbp - FES_START]
    mov rdi, [rbp - FES_ARGS]
    mov rsi, [rbp - FES_NPOS]
    mov rdx, [rbp - FES_KWN]
    lea rcx, [rbx + PyStrObject.data]
    add rcx, [rbp - FES_START]
    mov r9, [rbp - FES_AUTO]
    call fm_resolve_full
    ERR_NULL .fes_fail_colon
    pop rdx                     ; discard padding
    pop rdx                     ; colon position or -1
    cmp rdx, -1
    je .fes_plain_nested
    mov [rbp - FES_VAL], rax
    lea rdi, [rbx + PyStrObject.data + rdx + 1]
    mov rsi, [rbp - FES_POS]
    sub rsi, rdx
    dec rsi
    call str_new_heap
    mov [rbp - FES_NSPEC], rax
    sub rsp, 16                 ; the two-Value argument array
    mov rcx, [rbp - FES_VAL]
    mov [rsp], rcx              ; val
    mov [rsp + 8], rax          ; spec str
    mov rdi, rsp
    mov esi, 2
    call builtin_format_fn      ; err: 0 checked below
    add rsp, 16
    mov r12, rax
    mov rdi, [rbp - FES_NSPEC]
    call obj_decref
    mov rdi, [rbp - FES_VAL]
    DECREF_V rdi, rcx
    test r12, r12
    jz .fes_fail
    jmp .fes_append_nested
.fes_fail_colon:
    add rsp, 16
    jmp .fes_fail
.fes_plain_nested:
    push rax
    sub rsp, 8
    mov rdi, rax
    call obj_str                ; err: 0 checked below
    mov r12, rax
    add rsp, 8
    pop rdi
    DECREF_V rdi, rcx
    test r12, r12
    jz .fes_fail                ; str() of the field raised
.fes_append_nested:
    lea rdi, [rbp - FES_STATE]
    lea rsi, [r12 + PyStrObject.data]
    mov rdx, [r12 + PyStrObject.ob_size]
    call fmtbuf_append
    mov rdi, r12
    call obj_decref
    mov r12, [rbx + PyStrObject.ob_size]
    inc qword [rbp - FES_POS]   ; past the '}'
    jmp .fes_loop

.fes_finish:
    mov rdi, [rbp - FES_STATE]
    mov rsi, [rbp - FES_STATE + 8]
    call str_new_heap
    mov [rbp - FES_NSPEC], rax
    mov rdi, [rbp - FES_STATE]
    test rdi, rdi
    jz .fes_out
    call ap_free
.fes_out:
    mov rax, [rbp - FES_NSPEC]
    pop r12
    pop rbx
    leave
    ret

.fes_max_recursion:
    SET_EXC exc_ValueError_type, "Max string recursion exceeded"
    jmp .fes_fail
.fes_unterminated:
    SET_EXC exc_ValueError_type, "unmatched '{' in format spec"
.fes_fail:
    mov rdi, [rbp - FES_STATE]
    test rdi, rdi
    jz .fes_fail_out
    call ap_free
.fes_fail_out:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC fm_expand_spec

;; fm_name_equals(rdi = NUL-terminated name, rsi = bytes, rdx = length) -> eax
DEF_FUNC_LOCAL fm_name_equals
    xor ecx, ecx
.ne_loop:
    cmp rcx, rdx
    jge .ne_at_end
    movzx eax, byte [rdi + rcx]
    test al, al
    jz .ne_no
    movzx r8d, byte [rsi + rcx]
    cmp al, r8b
    jne .ne_no
    inc rcx
    jmp .ne_loop
.ne_at_end:
    cmp byte [rdi + rcx], 0
    jne .ne_no
    mov eax, 1
    leave
    ret
.ne_no:
    xor eax, eax
    leave
    ret
END_FUNC fm_name_equals

;; ============================================================================
;; fm_lookup(rdi = mapping, rsi = key str) -> rax = owned Value, or 0
;; Dispatches through tp_as_mapping->mp_subscript so dicts, dict subclasses
;; with __missing__/__getitem__, and arbitrary mappings all follow PyObject_GetItem.
;; ============================================================================
DEF_FUNC_LOCAL fm_lookup
    V_TEST_PTR rdi, rax
    ja .fml_none
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .fml_none
    mov rax, [rax + PyMappingMethods.mp_subscript]
    test rax, rax
    jz .fml_none
    call rax                    ; err: 0 with exception pending propagated to caller
    leave
    ret
.fml_none:
    push rdi
    push rdi
    call value_type
    mov rsi, rax
    CSTRING rdi, `'\x01' object is not subscriptable`
    call type_name_message
    mov rsi, rax
    lea rdi, [rel exc_TypeError_type]
    call set_exception
    pop rdi
    pop rdi
    xor eax, eax
    leave
    ret
END_FUNC fm_lookup

;; ============================================================================
;; str_method_format_map(rdi = args, rsi = nargs) -> rax = a formatted str
;; args[0] = self (the format string), args[1] = the mapping.
;; Fails: 0
;; ============================================================================
DEF_FUNC str_method_format_map
    cmp rsi, 2
    jne .fmap_error
    mov rsi, -1                 ; mapping mode: args[1] is the mapping
    xor edx, edx
    call str_format_core        ; err: 0 propagated directly to caller
    leave
    ret
.fmap_error:
    SET_EXC exc_TypeError_type, "format_map() takes exactly one argument"
    RET_NULL
    leave
    ret
END_FUNC str_method_format_map

;; ============================================================================
;; str_method_lstrip(args, nargs) -> new string with the left end stripped
;; args[0]=self, args[1]=chars (optional)
;; ============================================================================
DEF_FUNC_BARE str_method_lstrip
    mov edx, 1
    jmp str_strip_impl
END_FUNC str_method_lstrip

;; ============================================================================
;; str_method_rstrip(args, nargs) -> new string with the right end stripped
;; args[0]=self, args[1]=chars (optional)
;; ============================================================================
DEF_FUNC_BARE str_method_rstrip
    mov edx, 2
    jmp str_strip_impl
END_FUNC str_method_rstrip

;; ============================================================================
;; str_method_rsplit(args, nargs) -> list
;; Like split but from right. args[0]=self, args[1]=sep (optional)
;; For simplicity, implements same as split (no maxsplit from right)
;; ============================================================================
DEF_FUNC_BARE str_method_rsplit
    mov edx, 1                  ; scan from the right
    jmp str_split_impl
END_FUNC str_method_rsplit

;; ============================================================================
;; str.__getnewargs__(self) -> (str(self),)
;;
;; Lets a str SUBCLASS survive copy and pickle.  The reduction protocol
;; rebuilds an object as cls.__new__(cls, *args), and without these args it
;; would rebuild empty (e.g. S('')).
;;
;; The argument is a PLAIN str even when self is exact, as CPython's is: the
;; constructor is about to be given it, and handing a subclass instance back
;; into its own constructor is a different thing to ask for.
;; ============================================================================
global str_method_getnewargs
SGNA_STR   equ 8
SGNA_TUP   equ 16
SGNA_FRAME equ 32           ; + 0 pushes = 32, 16-aligned
DEF_FUNC str_method_getnewargs, SGNA_FRAME
    mov rdi, [rdi]                      ; args[0] = self, always a pointer
    mov rsi, [rdi + PyStrObject.ob_size]
    lea rdi, [rdi + PyStrObject.data]
    call str_new_heap
    test rax, rax
    jz .sgna_failed
    mov [rbp - SGNA_STR], rax
    mov edi, 1
    extern tuple_new
    call tuple_new
    test rax, rax
    jz .sgna_drop
    mov [rbp - SGNA_TUP], rax
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - SGNA_STR]
    mov [rdx], rcx                      ; the tuple takes the copy's reference
    leave
    ret
.sgna_drop:
    mov rdi, [rbp - SGNA_STR]
    call obj_decref
.sgna_failed:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC str_method_getnewargs

section .rodata
empty_str_cstr: db 0
