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
;; ============================================================================
DEF_FUNC sre_category
    cmp edi, SRE_CATEGORY_UNI_NOT_LINEBREAK
    ja .cat_false
    lea rax, [rel .cat_table]
    jmp [rax + rdi*8]

.cat_table:
    dq .cat_digit               ; 0 DIGIT
    dq .cat_not_digit           ; 1 NOT_DIGIT
    dq .cat_space               ; 2 SPACE
    dq .cat_not_space           ; 3 NOT_SPACE
    dq .cat_word                ; 4 WORD
    dq .cat_not_word            ; 5 NOT_WORD
    dq .cat_linebreak           ; 6 LINEBREAK
    dq .cat_not_linebreak       ; 7 NOT_LINEBREAK
    dq .cat_word                ; 8 LOC_WORD (same as WORD for us)
    dq .cat_not_word            ; 9 LOC_NOT_WORD
    dq .cat_uni_digit           ; 10 UNI_DIGIT
    dq .cat_uni_not_digit       ; 11 UNI_NOT_DIGIT
    dq .cat_uni_space           ; 12 UNI_SPACE
    dq .cat_uni_not_space       ; 13 UNI_NOT_SPACE
    dq .cat_uni_word            ; 14 UNI_WORD
    dq .cat_uni_not_word        ; 15 UNI_NOT_WORD
    dq .cat_uni_linebreak       ; 16 UNI_LINEBREAK
    dq .cat_uni_not_linebreak   ; 17 UNI_NOT_LINEBREAK

.cat_digit:
    cmp esi, '0'
    jb .cat_false
    cmp esi, '9'
    ja .cat_false
    jmp .cat_true

.cat_not_digit:
    cmp esi, '0'
    jb .cat_true
    cmp esi, '9'
    ja .cat_true
    jmp .cat_false

.cat_space:
    ; \t \n \v \f \r space
    cmp esi, ' '
    je .cat_true
    cmp esi, 0x09             ; \t
    jb .cat_false
    cmp esi, 0x0d             ; \r
    jbe .cat_true
    jmp .cat_false

.cat_not_space:
    cmp esi, ' '
    je .cat_false
    cmp esi, 0x09
    jb .cat_true
    cmp esi, 0x0d
    jbe .cat_false
    jmp .cat_true

.cat_word:
    ; [a-zA-Z0-9_]
    cmp esi, '_'
    je .cat_true
    cmp esi, '0'
    jb .cat_false
    cmp esi, '9'
    jbe .cat_true
    cmp esi, 'A'
    jb .cat_false
    cmp esi, 'Z'
    jbe .cat_true
    cmp esi, 'a'
    jb .cat_false
    cmp esi, 'z'
    jbe .cat_true
    jmp .cat_false

.cat_not_word:
    cmp esi, '_'
    je .cat_false
    cmp esi, '0'
    jb .cat_true
    cmp esi, '9'
    jbe .cat_false
    cmp esi, 'A'
    jb .cat_true
    cmp esi, 'Z'
    jbe .cat_false
    cmp esi, 'a'
    jb .cat_true
    cmp esi, 'z'
    jbe .cat_false
    jmp .cat_true

.cat_linebreak:
    cmp esi, 0x0a              ; \n
    je .cat_true
    cmp esi, 0x0d              ; \r
    je .cat_true
    jmp .cat_false

.cat_not_linebreak:
    cmp esi, 0x0a
    je .cat_false
    cmp esi, 0x0d
    je .cat_false
    jmp .cat_true

; Unicode categories — full Unicode 15.1 via uflags_of (str_case.asm)
UF_DECIMAL_BIT equ 2

.cat_uni_digit:
    cmp esi, '0'
    jb .cat_false
    cmp esi, '9'
    jbe .cat_true
    cmp esi, 128
    jb .cat_false
    mov edi, esi
    extern uflags_of
    call uflags_of
    test eax, UF_DECIMAL_BIT
    jnz .cat_true
    jmp .cat_false

.cat_uni_not_digit:
    cmp esi, '0'
    jb .cat_true
    cmp esi, '9'
    jbe .cat_false
    cmp esi, 128
    jb .cat_true
    mov edi, esi
    call uflags_of
    test eax, UF_DECIMAL_BIT
    jz .cat_true
    jmp .cat_false

.cat_uni_space:
    cmp esi, ' '
    je .cat_true
    cmp esi, 0x09
    jb .cat_false
    cmp esi, 0x0d
    jbe .cat_true
    ; Unicode whitespace: \u0085, \u00A0, \u2000-\u200A, etc.
    cmp esi, 0x85
    je .cat_true
    cmp esi, 0xa0
    je .cat_true
    cmp esi, 0x1680
    je .cat_true
    cmp esi, 0x2000
    jb .cat_false
    cmp esi, 0x200a
    jbe .cat_true
    cmp esi, 0x2028
    je .cat_true
    cmp esi, 0x2029
    je .cat_true
    cmp esi, 0x202f
    je .cat_true
    cmp esi, 0x205f
    je .cat_true
    cmp esi, 0x3000
    je .cat_true
    jmp .cat_false

.cat_uni_not_space:
    ; Invert of uni_space
    cmp esi, ' '
    je .cat_false
    cmp esi, 0x09
    jb .cat_true
    cmp esi, 0x0d
    jbe .cat_false
    cmp esi, 0x85
    je .cat_false
    cmp esi, 0xa0
    je .cat_false
    cmp esi, 0x1680
    je .cat_false
    cmp esi, 0x2000
    jb .cat_true
    cmp esi, 0x200a
    jbe .cat_false
    cmp esi, 0x2028
    je .cat_false
    cmp esi, 0x2029
    je .cat_false
    cmp esi, 0x202f
    je .cat_false
    cmp esi, 0x205f
    je .cat_false
    cmp esi, 0x3000
    je .cat_false
    jmp .cat_true

.cat_uni_word:
    ; ASCII word chars first
    cmp esi, '_'
    je .cat_true
    cmp esi, '0'
    jb .cat_false
    cmp esi, '9'
    jbe .cat_true
    cmp esi, 'A'
    jb .cat_false
    cmp esi, 'Z'
    jbe .cat_true
    cmp esi, 'a'
    jb .cat_false
    cmp esi, 'z'
    jbe .cat_true
    ; Check Unicode letter/digit ranges
    push rdi
    push rsi
    mov edi, esi
    call sre_uni_isword
    pop rsi
    pop rdi
    test eax, eax
    jnz .cat_true
    jmp .cat_false

.cat_uni_not_word:
    cmp esi, '_'
    je .cat_false
    cmp esi, '0'
    jb .cat_true
    cmp esi, '9'
    jbe .cat_false
    cmp esi, 'A'
    jb .cat_true
    cmp esi, 'Z'
    jbe .cat_false
    cmp esi, 'a'
    jb .cat_true
    cmp esi, 'z'
    jbe .cat_false
    push rdi
    push rsi
    mov edi, esi
    call sre_uni_isword
    pop rsi
    pop rdi
    test eax, eax
    jnz .cat_false
    jmp .cat_true

.cat_uni_linebreak:
    cmp esi, 0x0a
    je .cat_true
    cmp esi, 0x0d
    je .cat_true
    cmp esi, 0x0b              ; \v
    je .cat_true
    cmp esi, 0x0c              ; \f
    je .cat_true
    cmp esi, 0x85              ; NEL
    je .cat_true
    cmp esi, 0x2028            ; LINE SEPARATOR
    je .cat_true
    cmp esi, 0x2029            ; PARAGRAPH SEPARATOR
    je .cat_true
    jmp .cat_false

.cat_uni_not_linebreak:
    cmp esi, 0x0a
    je .cat_false
    cmp esi, 0x0d
    je .cat_false
    cmp esi, 0x0b
    je .cat_false
    cmp esi, 0x0c
    je .cat_false
    cmp esi, 0x85
    je .cat_false
    cmp esi, 0x2028
    je .cat_false
    cmp esi, 0x2029
    je .cat_false

.cat_true:
    mov eax, 1
    leave
    ret
.cat_false:
    xor eax, eax
    leave
    ret
END_FUNC sre_category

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

