; sre_char.asm - the character layer of the SRE engine
;
; Character-layer helpers for the SRE engine: fetching a code point from the
; subject, \d/\s/\w categories, character sets, position assertions, and case
; folding.

%include "macros.inc"
%include "object.inc"
%include "sre.inc"

;; ============================================================================
;; sre_getchar(SRE_State* state, i64 index) -> u32 codepoint
;; Get character at given index. ASCII fast path or codepoint_buf lookup.
;; ============================================================================
DEF_FUNC_BARE sre_getchar
    ; rdi = state, rsi = index
    mov rax, [rdi + SRE_State.codepoint_buf]
    test rax, rax
    jnz .unicode
    ; ASCII: byte at str_begin[index]
    mov rax, [rdi + SRE_State.str_begin]
    movzx eax, byte [rax + rsi]
    ret
.unicode:
    ; Unicode: u32 at codepoint_buf[index]
    mov eax, [rax + rsi*4]
    ret
END_FUNC sre_getchar

;; ============================================================================
;; sre_category(u32 category_code, u32 ch) -> 0/1
;; Check if character matches a category.
;; rdi = category code, esi = character codepoint
;;
;; The codes come in pairs, the odd one the negation of the even one before
;; it.  ASCII is answered from sre_ascii_categories; above it only the UNI_
;; categories have members.
;; ============================================================================
DEF_FUNC sre_category, 8        ; + 1 push = 16, 16-aligned
    push rbx
    cmp edi, SRE_CATEGORY_UNI_NOT_LINEBREAK
    ja .cat_unknown
    cmp esi, 128
    jae .cat_wide
    shl edi, 4                  ; 128 bits a category
    lea rcx, [rel sre_ascii_categories]
    add rcx, rdi
    mov eax, esi
    shr eax, 5
    mov ecx, [rcx + rax*4]
    xor eax, eax
    bt ecx, esi
    setc al
    pop rbx
    leave
    ret
.cat_unknown:
    xor eax, eax
    pop rbx
    leave
    ret

.cat_wide:
    mov ebx, edi
    and ebx, 1                  ; 1 = the answer is the opposite
    shr edi, 1
    cmp edi, SRE_CATEGORY_UNI_WORD / 2
    je .cat_wide_word
    cmp edi, SRE_CATEGORY_UNI_DIGIT / 2
    je .cat_wide_digit
    cmp edi, SRE_CATEGORY_UNI_SPACE / 2
    je .cat_wide_space
    cmp edi, SRE_CATEGORY_UNI_LINEBREAK / 2
    je .cat_wide_linebreak
.cat_out:                       ; not a member
    mov eax, ebx
    pop rbx
    leave
    ret
.cat_in:
    mov eax, ebx
    xor eax, 1
    pop rbx
    leave
    ret

.cat_wide_word:
    mov edi, esi
    call sre_uni_isword
    test eax, eax
    jnz .cat_in
    jmp .cat_out

.cat_wide_digit:
    mov edi, esi
    extern uflags_of
    call uflags_of
    test eax, UF_DECIMAL_BIT
    jnz .cat_in
    jmp .cat_out

.cat_wide_space:
    cmp esi, 0x85
    je .cat_in
    cmp esi, 0xa0
    je .cat_in
    cmp esi, 0x1680
    je .cat_in
    cmp esi, 0x2000
    jb .cat_out
    cmp esi, 0x200a
    jbe .cat_in
    cmp esi, 0x2028
    je .cat_in
    cmp esi, 0x2029
    je .cat_in
    cmp esi, 0x202f
    je .cat_in
    cmp esi, 0x205f
    je .cat_in
    cmp esi, 0x3000
    je .cat_in
    jmp .cat_out

.cat_wide_linebreak:
    cmp esi, 0x85               ; NEL
    je .cat_in
    cmp esi, 0x2028             ; LINE SEPARATOR
    je .cat_in
    cmp esi, 0x2029             ; PARAGRAPH SEPARATOR
    je .cat_in
    jmp .cat_out
END_FUNC sre_category

UF_DECIMAL_BIT equ 2

; A category's ASCII members as 128 bits, then those of its negation.
%macro ASCII_CATEGORY 4
    dd %1, %2, %3, %4
    dd ~(%1) & 0xffffffff, ~(%2) & 0xffffffff, ~(%3) & 0xffffffff, ~(%4) & 0xffffffff
%endmacro

section .rodata
align 16
sre_ascii_categories:           ; indexed by SRE_CATEGORY_*
    ASCII_CATEGORY 0, 0x03ff0000, 0, 0                          ; DIGIT
    ASCII_CATEGORY 0x00003e00, 1, 0, 0                          ; SPACE
    ASCII_CATEGORY 0, 0x03ff0000, 0x87fffffe, 0x07fffffe        ; WORD
    ASCII_CATEGORY 0x00000400, 0, 0, 0                          ; LINEBREAK
    ASCII_CATEGORY 0, 0x03ff0000, 0x87fffffe, 0x07fffffe        ; LOC_WORD
    ASCII_CATEGORY 0, 0x03ff0000, 0, 0                          ; UNI_DIGIT
    ASCII_CATEGORY 0xf0003e00, 1, 0, 0                          ; UNI_SPACE
    ASCII_CATEGORY 0, 0x03ff0000, 0x87fffffe, 0x07fffffe        ; UNI_WORD
    ASCII_CATEGORY 0x70003c00, 0, 0, 0                          ; UNI_LINEBREAK
section .text

;; ============================================================================
;; sre_span(rdi = SRE_State*, rsi = u32* set, rdx = pos, rcx = end,
;;          r8d = want) -> rax = the first position in [pos, end) whose
;;          character's membership in the set is not `want`, or end
;;
;; The set may open with NEGATE.  One that is a single category or a single
;; bitmap, which is most of them, is tested against its bits in place; the
;; characters those bits do not reach, and every other set, go through
;; sre_charset.
;; ============================================================================
SPN_STATE equ 8
SPN_LIMIT equ 16                ; code points below this are in the bitmap
SPN_FRAME equ 24                ; + 5 pushes = 64, 16-aligned
DEF_FUNC sre_span, SPN_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov [rbp - SPN_STATE], rdi
    mov r13, rsi
    mov rbx, rdx
    mov r12, rcx
    mov r14d, r8d
    cmp dword [r13], SRE_OP_NEGATE
    jne .spn_positive
    xor r14d, 1
    add r13, 4
.spn_positive:
    xor r15d, r15d
    xor ecx, ecx                ; no bitmap: nothing is below the limit
    cmp dword [r13], SRE_OP_CATEGORY
    je .spn_category
    cmp dword [r13], SRE_OP_CHARSET
    jne .spn_start
    cmp dword [r13 + 4 + 32], SRE_OP_FAILURE
    jne .spn_start
    lea r15, [r13 + 4]
    mov ecx, 256
    jmp .spn_start
.spn_category:
    mov eax, [r13 + 4]
    cmp eax, SRE_CATEGORY_UNI_NOT_LINEBREAK
    ja .spn_start
    cmp dword [r13 + 8], SRE_OP_FAILURE
    jne .spn_start
    shl eax, 4
    lea r15, [rel sre_ascii_categories]
    add r15, rax
    mov ecx, 128
.spn_start:
    mov [rbp - SPN_LIMIT], rcx

.spn_reload:                    ; r8 = the characters, r9d = the limit
    mov r9d, [rbp - SPN_LIMIT]
    mov rdi, [rbp - SPN_STATE]
    mov r8, [rdi + SRE_State.codepoint_buf]
    test r8, r8
    jnz .spn_wide
    mov r8, [rdi + SRE_State.str_begin]
.spn_byte:
    cmp rbx, r12
    jae .spn_done
    movzx eax, byte [r8 + rbx]
    cmp eax, r9d
    jae .spn_ask
    mov ecx, eax
    shr ecx, 5
    mov edx, [r15 + rcx*4]
    xor ecx, ecx
    bt edx, eax
    setc cl
    cmp ecx, r14d
    jne .spn_done
    inc rbx
    jmp .spn_byte

.spn_wide:
    cmp rbx, r12
    jae .spn_done
    mov eax, [r8 + rbx*4]
    cmp eax, r9d
    jae .spn_ask
    mov ecx, eax
    shr ecx, 5
    mov edx, [r15 + rcx*4]
    xor ecx, ecx
    bt edx, eax
    setc cl
    cmp ecx, r14d
    jne .spn_done
    inc rbx
    jmp .spn_wide

.spn_ask:
    mov rdi, r13
    mov esi, eax
    call sre_charset
    cmp eax, r14d
    jne .spn_done
    inc rbx
    jmp .spn_reload

.spn_done:
    mov rax, rbx
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sre_span

;; ============================================================================
;; sre_char_span(rdi = SRE_State*, esi = ch, rdx = pos, rcx = end,
;;               r8d = want) -> rax = the first position in [pos, end) where
;;               "the character is ch" is not `want`, or end
;; ABI: leaf
;; ============================================================================
DEF_FUNC_BARE sre_char_span
    mov rax, rdx
    mov r9, [rdi + SRE_State.codepoint_buf]
    test r9, r9
    jnz .csp_wide
    mov r9, [rdi + SRE_State.str_begin]
.csp_byte:
    cmp rax, rcx
    jae .csp_done
    movzx edx, byte [r9 + rax]
    xor r10d, r10d
    cmp edx, esi
    sete r10b
    cmp r10d, r8d
    jne .csp_done
    inc rax
    jmp .csp_byte
.csp_wide:
    cmp rax, rcx
    jae .csp_done
    xor r10d, r10d
    cmp [r9 + rax*4], esi
    sete r10b
    cmp r10d, r8d
    jne .csp_done
    inc rax
    jmp .csp_wide
.csp_done:
    ret
END_FUNC sre_char_span

;; ============================================================================
;; sre_item_run(rdi = SRE_State*, rsi = u32* item, rdx = pos, rcx = max)
;;   -> rax = how many characters from pos on match the item one after the
;;      other, at most max
;;
;; The item is the body of a REPEAT_ONE and its kin: one character wide, no
;; groups in it, and ended by SUCCESS.  A kind with no loop here is handed to
;; sre_match a character at a time, and an error it raises is left in
;; SRE_State.error.
;; ============================================================================
SIR_START equ 8
SIR_FRAME equ 16                ; + 4 pushes = 48, 16-aligned
DEF_FUNC sre_item_run, SIR_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - SIR_START], rdx

    ; The item has to be inside the program: see .dispatch in sre_match.
    mov rax, [rbx + SRE_State.pattern]
    test rax, rax
    jz .sir_inside
    mov rdx, [rax + SRE_PatternObject.code_len]
    shl rdx, 2
    add rdx, [rax + SRE_PatternObject.code]
    cmp r12, rdx
    jae .sir_done
.sir_inside:

    SRE_SUBJECT_LEN rbx
    mov r14, rax                ; r14 = where the run has to end
    sub rax, r13
    jbe .sir_done
    mov edx, SRE_MAXREPEAT
    cmp rcx, rdx
    je .sir_no_max              ; "unlimited", however long the subject
    cmp rcx, rax
    jae .sir_no_max
    lea r14, [r13 + rcx]
.sir_no_max:

    mov rdi, rbx
    mov rdx, r13
    mov rcx, r14
    mov r8d, 1
    mov eax, [r12]
    cmp eax, SRE_OP_IN
    je .sir_in
    cmp eax, SRE_OP_LITERAL
    je .sir_literal
    cmp eax, SRE_OP_NOT_LITERAL
    je .sir_not_literal
    cmp eax, SRE_OP_ANY
    je .sir_any
    cmp eax, SRE_OP_ANY_ALL
    je .sir_any_all

.sir_each:
    cmp r13, r14
    jae .sir_done
    mov [rbx + SRE_State.str_pos], r13
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx                ; a sub-pattern: its SUCCESS is not the match
    extern sre_match
    call sre_match
    test eax, eax
    jz .sir_done
    mov rax, [rbx + SRE_State.str_pos]
    cmp rax, r13
    jbe .sir_done               ; an item of no width, which no compiler emits
    mov r13, rax
    jmp .sir_each

.sir_in:
    lea rsi, [r12 + 8]          ; past IN and its skip
    call sre_span
    jmp .sir_have
.sir_any:
    mov esi, 10
    xor r8d, r8d
    jmp .sir_char
.sir_not_literal:
    xor r8d, r8d
.sir_literal:
    mov esi, [r12 + 4]
.sir_char:
    call sre_char_span
    jmp .sir_have
.sir_any_all:
    mov rax, r14
.sir_have:
    mov r13, rax

.sir_done:
    mov rax, r13
    sub rax, [rbp - SIR_START]
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sre_item_run

;; ============================================================================
;; sre_charset(u32* set, u32 ch) -> 0/1
;; Check if ch is in a character set (IN opcode's set data).
;; Set format: sequence of (opcode, args...) terminated by SRE_OP_FAILURE.
;; ============================================================================
SM_FRAME  equ 16            ; + 2 pushes = 32

DEF_FUNC sre_charset, SM_FRAME
    push rbx
    push r12

    mov rbx, rdi              ; rbx = u32* set pointer
    mov r12d, esi              ; r12d = character

.cs_loop:
    mov eax, [rbx]             ; opcode
    add rbx, 4

    cmp eax, SRE_OP_FAILURE
    je .cs_false

    cmp eax, SRE_OP_LITERAL
    je .cs_literal
    cmp eax, SRE_OP_RANGE
    je .cs_range
    cmp eax, SRE_OP_RANGE_UNI_IGNORE
    je .cs_range_uni_ignore
    cmp eax, SRE_OP_NEGATE
    je .cs_negate
    cmp eax, SRE_OP_CATEGORY
    je .cs_category
    cmp eax, SRE_OP_CHARSET
    je .cs_charset_block
    cmp eax, SRE_OP_BIGCHARSET
    je .cs_bigcharset
    ; Unknown opcode — skip (shouldn't happen)
    jmp .cs_false

.cs_literal:
    mov eax, [rbx]             ; literal value
    add rbx, 4
    cmp eax, r12d
    je .cs_true
    jmp .cs_loop

.cs_range:
    mov eax, [rbx]             ; low
    mov ecx, [rbx + 4]        ; high
    add rbx, 8
    cmp r12d, eax
    jb .cs_loop
    cmp r12d, ecx
    jbe .cs_true
    jmp .cs_loop

.cs_range_uni_ignore:
    ; Same as range but case-insensitive: check original char, its Unicode
    ; lowercase, and its Unicode uppercase (for ranges like [\U00010400-\U00010427]
    ; whose bounds are uppercase).
    mov eax, [rbx]
    mov ecx, [rbx + 4]
    add rbx, 8
    ; Check original char
    cmp r12d, eax
    jb .cs_rui_try_lower
    cmp r12d, ecx
    jbe .cs_true
.cs_rui_try_lower:
    ; Try Unicode-lowercased char
    mov edi, r12d
    call sre_unicode_tolower
    cmp eax, [rbx - 8]        ; low
    jb .cs_rui_try_upper
    cmp eax, [rbx - 4]        ; high
    jbe .cs_true
.cs_rui_try_upper:
    ; Try Unicode-uppercased char (CPython sre_lib.h RANGE_UNI_IGNORE)
    mov edi, r12d
    call sre_unicode_toupper
    cmp eax, [rbx - 8]        ; low
    jb .cs_loop
    cmp eax, [rbx - 4]        ; high
    jbe .cs_true
    jmp .cs_loop

.cs_negate:
    ; Negate is handled by caller; in the set, it just flips result
    ; CPython handles this at the IN opcode level, not here
    ; We track it via a flag; for now, just continue
    jmp .cs_loop

.cs_category:
    mov edi, [rbx]             ; category code
    add rbx, 4
    mov esi, r12d              ; character
    call sre_category
    test eax, eax
    jnz .cs_true
    jmp .cs_loop

.cs_charset_block:
    ; 256-bit bitmap: 8 x u32 words
    ; Check if ch < 256
    cmp r12d, 256
    jae .cs_charset_skip
    ; Bit test: word = ch >> 5, bit = ch & 31
    mov eax, r12d
    shr eax, 5
    mov ecx, [rbx + rax*4]    ; get the u32 word
    mov eax, r12d
    and eax, 31
    bt ecx, eax
    jc .cs_true
.cs_charset_skip:
    add rbx, 32               ; skip 8 u32 words (256 bits)
    jmp .cs_loop

.cs_bigcharset:
    ; BIGCHARSET <count> <256-byte block map> <count * 32-byte bitmaps>
    ;
    ; The map comes FIRST.  _optimize_charset builds the operand as
    ; `[block] + mapping + data`, and this read the two the other way round:
    ; the block number came out of the middle of a bitmap and the bitmap out
    ; of the middle of the map.  For [a-z] under IGNORECASE the map is almost
    ; all 2s, so the "bitmap" it landed on was 0x02020202 and exactly the code
    ; points congruent to 1 mod 8 matched -- a, i, q, y and nothing else.
    mov eax, [rbx]             ; number of blocks
    add rbx, 4
    mov ecx, r12d
    shr ecx, 8                 ; the code point's high byte
    cmp ecx, 256
    jae .cs_big_skip           ; above U+FFFF, which the map does not reach
    movzx ecx, byte [rbx + rcx]     ; map[ch >> 8] = which bitmap
    imul ecx, ecx, 32               ; each is 256 bits
    lea rdx, [rbx + 256]            ; the bitmaps follow the map
    add rdx, rcx
    mov eax, r12d
    and eax, 0xff
    shr eax, 5
    mov eax, [rdx + rax*4]
    mov ecx, r12d
    and ecx, 31
    bt eax, ecx
    jc .cs_true
.cs_big_skip:
    ; Skip past bigcharset data: blocks + index
    mov eax, [rbx - 4]        ; block count
    imul eax, eax, 32
    add eax, 256               ; + index table
    lea rbx, [rbx + rax]
    jmp .cs_loop

.cs_true:
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret
.cs_false:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC sre_charset

;; ============================================================================
;; sre_at(SRE_State* state, i64 pos, u32 at_code) -> 0/1
;; Check position assertion (^, $, \b, etc.)
;; ============================================================================
SA_CAT   equ 8              ; which word category \b and \B ask about
SA_S1     equ 24            ; spill slots, by nesting depth
SA_S2     equ 32
SA_FRAME  equ 32            ; 16 + 16 slots, + 0 pushes = 32, 16-aligned
DEF_FUNC sre_at, SA_FRAME
    ; rdi = state, rsi = pos, edx = at_code
    mov r8, rdi                ; r8 = state
    mov r9, rsi                ; r9 = pos
    mov ecx, edx               ; ecx = at_code
    ; \b and \B test word-character membership using either ASCII (default, for
    ; bytes patterns and re.ASCII) or Unicode categories (for UNI_ opcodes on
    ; str patterns).
    mov qword [rbp - SA_CAT], SRE_CATEGORY_WORD

    cmp ecx, SRE_AT_BEGINNING
    je .at_beginning
    cmp ecx, SRE_AT_BEGINNING_STRING
    je .at_beginning_string
    cmp ecx, SRE_AT_BEGINNING_LINE
    je .at_beginning_line
    cmp ecx, SRE_AT_END
    je .at_end
    cmp ecx, SRE_AT_END_LINE
    je .at_end_line
    cmp ecx, SRE_AT_END_STRING
    je .at_end_string
    cmp ecx, SRE_AT_BOUNDARY
    je .at_word_boundary
    cmp ecx, SRE_AT_NON_BOUNDARY
    je .at_non_boundary
    cmp ecx, SRE_AT_UNI_BOUNDARY
    je .at_uni_boundary
    cmp ecx, SRE_AT_UNI_NON_BOUNDARY
    je .at_uni_non_boundary
    cmp ecx, SRE_AT_LOC_BOUNDARY
    je .at_word_boundary
    cmp ecx, SRE_AT_LOC_NON_BOUNDARY
    je .at_non_boundary
    ; Unknown
    xor eax, eax
    leave
    ret

.at_beginning:
    ; AT_BEGINNING: pos == 0 (same as AT_BEGINNING_STRING per CPython)
    test r9, r9
    jz .at_true
    jmp .at_false

.at_beginning_string:
    ; AT_BEGINNING_STRING: pos == 0
    test r9, r9
    jz .at_true
    jmp .at_false

.at_beginning_line:
    ; pos == 0 or char[pos-1] == '\n'
    test r9, r9
    jz .at_true
    ; Get char at pos-1
    lea rsi, [r9 - 1]
    mov rdi, r8
    call sre_getchar
    cmp eax, 0x0a
    je .at_true
    jmp .at_false

.at_end:
    ; pos == len or (pos == len-1 and char[pos] == '\n')
    SRE_SUBJECT_LEN r8
.at_end_check:
    cmp r9, rax
    je .at_true
    lea rcx, [rax - 1]
    cmp r9, rcx
    jne .at_false
    ; Check if char[pos] == '\n'
    mov rdi, r8
    mov rsi, r9
    call sre_getchar
    cmp eax, 0x0a
    je .at_true
    jmp .at_false

.at_end_line:
    ; pos == len or char[pos] == '\n'
    SRE_SUBJECT_LEN r8
.at_endline_check:
    cmp r9, rax
    je .at_true
    mov rdi, r8
    mov rsi, r9
    call sre_getchar
    cmp eax, 0x0a
    je .at_true
    jmp .at_false

.at_end_string:
    ; pos == len
    SRE_SUBJECT_LEN r8
.at_endstr_check:
    cmp r9, rax
    je .at_true
    jmp .at_false

.at_uni_boundary:
    ; sre_uni_isword's category, which \w has always used and \b had not.
    mov qword [rbp - SA_CAT], SRE_CATEGORY_UNI_WORD
    jmp .at_word_boundary
.at_uni_non_boundary:
    mov qword [rbp - SA_CAT], SRE_CATEGORY_UNI_WORD
    jmp .at_non_boundary

.at_word_boundary:
    ; \b: word status differs at pos-1 and pos
    ; CPython returns 0 from both \b and \B on an EMPTY subject, before it
    ; looks at either side (sre_lib.h, SRE_AT_BOUNDARY).  Without the early
    ; out, \B saw "not a word on the left, not a word on the right, therefore
    ; the same" and matched.
    SRE_SUBJECT_LEN r8
.wb_empty_done:
    test rax, rax
    jz .at_false
    mov [rbp - SA_S1], r8
    mov [rbp - SA_S2], r9
    ; Get "is word" for pos-1
    xor r10d, r10d             ; left_is_word = 0
    test r9, r9
    jz .wb_check_right
    lea rsi, [r9 - 1]
    mov rdi, r8
    call sre_getchar
    mov rdi, [rbp - SA_CAT]
    mov esi, eax
    call sre_category
    mov r10d, eax
.wb_check_right:
    mov r9, [rbp - SA_S2]
    mov r8, [rbp - SA_S1]
    ; Get "is word" for pos
    xor r11d, r11d             ; right_is_word = 0
    ; Get string length
    SRE_SUBJECT_LEN r8
.wb_right_check:
    cmp r9, rax
    jge .wb_compare
    mov [rbp - SA_S1], r10
    mov rdi, r8
    mov rsi, r9
    call sre_getchar
    mov rdi, [rbp - SA_CAT]
    mov esi, eax
    call sre_category
    mov r11d, eax
    mov r10, [rbp - SA_S1]
.wb_compare:
    cmp r10d, r11d
    jne .at_true
    jmp .at_false

.at_non_boundary:
    ; \B: word status same at pos-1 and pos
    ; CPython returns 0 from both \b and \B on an EMPTY subject, before it
    ; looks at either side (sre_lib.h, SRE_AT_BOUNDARY).  Without the early
    ; out, \B saw "not a word on the left, not a word on the right, therefore
    ; the same" and matched.
    SRE_SUBJECT_LEN r8
.nb_empty_done:
    test rax, rax
    jz .at_false
    mov [rbp - SA_S1], r8
    mov [rbp - SA_S2], r9
    xor r10d, r10d
    test r9, r9
    jz .nb_check_right
    lea rsi, [r9 - 1]
    mov rdi, r8
    call sre_getchar
    mov rdi, [rbp - SA_CAT]
    mov esi, eax
    call sre_category
    mov r10d, eax
.nb_check_right:
    mov r9, [rbp - SA_S2]
    mov r8, [rbp - SA_S1]
    xor r11d, r11d
    SRE_SUBJECT_LEN r8
.nb_right_check:
    cmp r9, rax
    jge .nb_compare
    mov [rbp - SA_S1], r10
    mov rdi, r8
    mov rsi, r9
    call sre_getchar
    mov rdi, [rbp - SA_CAT]
    mov esi, eax
    call sre_category
    mov r11d, eax
    mov r10, [rbp - SA_S1]
.nb_compare:
    cmp r10d, r11d
    je .at_true
    jmp .at_false

.at_true:
    mov eax, 1
    leave
    ret
.at_false:
    xor eax, eax
    leave
    ret
END_FUNC sre_at

;; ============================================================================
;; sre_ascii_tolower(u32 ch) -> u32
;; ============================================================================
DEF_FUNC_BARE sre_ascii_tolower
    mov eax, edi
    cmp eax, 'A'
    jb .no_lower
    cmp eax, 'Z'
    ja .no_lower
    add eax, 32
.no_lower:
    ret
END_FUNC sre_ascii_tolower

;; ============================================================================
;; sre_unicode_tolower(u32 ch) -> u32
;; Full Unicode 15.1 single-codepoint lowercase via ucase_find (str_case.asm).
;; ============================================================================
DEF_FUNC_BARE sre_unicode_tolower
    mov eax, edi
    cmp eax, 128
    jae .sut_uni
    cmp eax, 'A'
    jb .no_lower
    cmp eax, 'Z'
    ja .no_lower
    add eax, 32
    ret
.sut_uni:
    ; Two multi-char lower expansions whose simple 1:1 Unicode lowercase
    ; CPython's _sre.unicode_tolower maps directly.
    cmp eax, 0x0130             ; LATIN CAPITAL LETTER I WITH DOT ABOVE -> 'i'
    jne .sut_chk_sharp
    mov eax, 'i'
    ret
.sut_chk_sharp:
    cmp eax, 0x1E9E             ; LATIN CAPITAL LETTER SHARP S -> 0xDF
    jne .sut_lookup
    mov eax, 0xDF
    ret
.sut_lookup:
    sub rsp, 8
    extern ucase_find
    call ucase_find
    add rsp, 8
    test rax, rax
    jz .sut_same
    cmp dword [rax + 24], -1    ; UC_EXP != -1 => multi-char expansion
    jne .sut_same
    mov eax, [rax + 12]         ; UC_LOWER signed delta
    add eax, edi
    ret
.sut_same:
    mov eax, edi
.no_lower:
    ret
END_FUNC sre_unicode_tolower

;; ============================================================================
;; sre_unicode_toupper(u32 ch) -> u32
;; Full Unicode 15.1 single-codepoint uppercase via ucase_find (str_case.asm).
;; ============================================================================
DEF_FUNC_BARE_LOCAL sre_unicode_toupper
    mov eax, edi
    cmp eax, 128
    jae .sutu_uni
    cmp eax, 'a'
    jb .sutu_ret
    cmp eax, 'z'
    ja .sutu_ret
    sub eax, 32
    ret
.sutu_uni:
    sub rsp, 8
    call ucase_find
    add rsp, 8
    test rax, rax
    jz .sutu_same
    cmp dword [rax + 24], -1    ; UC_EXP != -1 => multi-char expansion
    jne .sutu_same
    mov eax, [rax + 8]          ; UC_UPPER signed delta
    add eax, edi
    ret
.sutu_same:
    mov eax, edi
.sutu_ret:
    ret
END_FUNC sre_unicode_toupper

;; ============================================================================
;; sre_uni_isword(u32 codepoint) -> 0/1
;; Check if codepoint is a Unicode word character (CPython SRE_UNI_IS_WORD:
;; '_' or Py_UNICODE_ISALNUM, i.e. Alpha | Decimal | Digit | Numeric via
;; Unicode 15.1 uflags_of).
;; edi = codepoint (already checked not ASCII by caller)
;; ============================================================================
UF_ALNUM_BITS equ 1 | 2 | 4 | 8        ; UF_ALPHA | UF_DECIMAL | UF_DIGIT | UF_NUMERIC
DEF_FUNC sre_uni_isword
    cmp edi, '_'
    je .uw_true
    call uflags_of
    test eax, UF_ALNUM_BITS
    jnz .uw_true
    xor eax, eax
    leave
    ret
.uw_true:
    mov eax, 1
    leave
    ret
END_FUNC sre_uni_isword

