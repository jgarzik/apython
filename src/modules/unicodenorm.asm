; modules/unicodenorm.asm - the four normal forms, over the generated tables
;
; `unicodedata.normalize` and `unicodedata.decomposition`, which were the two
; functions the module did not have: they need the decomposition mappings, the
; canonical combining classes and the pairs that recompose, which is an order
; of magnitude more data than the seven properties in unicodedataprops.asm.
; src/compiler/gen_unicodenorm.py emits it; `make regen` rewrites it.
;
; The algorithm is UAX #15 and is the same four steps whichever form is asked
; for:
;
;   1. decompose -- fully, because the table is already fully expanded, so
;      each character is looked up once and nothing recurses.  A canonical
;      decomposition for NFD and NFC; a compatibility one, which subsumes it,
;      for NFKD and NFKC.
;   2. reorder -- a stable insertion sort over each run of non-starters, by
;      canonical combining class.  Stability is not an optimisation here: it
;      is what the standard specifies, and an unstable sort gives a different
;      (and wrong) answer for three or more marks of equal class.
;   3. compose, for NFC and NFKC only -- walk left to right holding the last
;      starter, and fold each following character into it when the pair is in
;      the table and nothing of an equal-or-higher class stands between them.
;   4. encode.
;
; Hangul is in neither table: both directions are arithmetic, and doing it
; that way is what keeps 11,172 syllables and their 3 x 19 x 21 x 28 jamo out
; of the generated file.
;
; The intermediate is an array of CODE POINTS rather than UTF-8, because step
; 2 reorders and step 3 deletes, and doing either in a variable-width encoding
; means moving bytes for every swap.  UdnBuf below is that array; it grows by
; doubling and is freed on every exit, including the raising ones.
;
; A Python reference for all of this, checked against CPython's own
; normalize() over every code point and 200,000 random sequences, is what the
; tables were verified with before any of this was written.

%include "macros.inc"
%include "object.inc"
%include "value.inc"

section .text

extern ap_malloc
extern ap_free
extern ap_realloc
extern str_new_heap
extern bool_true
extern bool_false
extern str_type
extern obj_incref
extern obj_decref
extern exc_TypeError_type
extern exc_ValueError_type
extern set_exception

extern udn_index
extern udn_index_count
extern udn_pool
extern udn_pairs
extern udn_pair_count
extern udn_class_index
extern udn_classes
extern udn_tags
extern udn_raw_index
extern udn_raw_count
extern udn_raw_pool

; Which DATABASE the lookups read.  There are two: the current one, and the
; frozen Unicode 3.2 copy `stringprep` is written against (ucd_3_2_0).  They
; have identical table shapes and differ only in their contents, so one engine
; serves both and the only thing that varies is where it reads.
;
; The pointer is a file-scoped word rather than an argument threaded through
; eight functions, and what makes that safe is that NOTHING here runs Python:
; the input is a str's own bytes, the tables are integers, and the only calls
; out are to the allocator and to str_new_heap.  So normalize() cannot re-enter
; itself, and a signal handler runs at the top of the eval loop rather than
; inside a builtin.  Each entry point sets it before the first lookup.
struc UdnTables
    .index:       resq 1
    .index_count: resq 1
    .pool:        resq 1
    .pairs:       resq 1
    .pair_count:  resq 1
    .class_index: resq 1
    .classes:     resq 1
    .raw_index:   resq 1
    .raw_count:   resq 1
    .raw_pool:    resq 1
    .tags:        resq 1
endstruc

; One row of udn_index: the code point, then the canonical span and the
; compatibility span into udn_pool.  Five dwords, so the stride is 20 and a
; binary search multiplies rather than shifts.
UDN_ROW      equ 20
UDN_ROW_CP   equ 0
UDN_ROW_CO   equ 4
UDN_ROW_CL   equ 8
UDN_ROW_KO   equ 12
UDN_ROW_KL   equ 16

; The word of each code point: its canonical combining class in the low byte,
; and in the high one these flags.  Each of the first four says that a string
; with the character in it may not be in that form already; a string with none
; of them is, whatever order its characters come in.  gen_unicodenorm.py has
; the same five.
CLS_NFD    equ 0x100
CLS_NFKD   equ 0x200
CLS_NFC    equ 0x400
CLS_NFKC   equ 0x800
CLS_SECOND equ 0x1000               ; can be the second half of a pair

; UDN_CLASS: eax = the class word of the code point in edi.  r10 and r11 hold
; the two tables, from UDN_CLASS_TABLES.  Clobbers edx.
%macro UDN_CLASS_TABLES 0
    mov r11, [gs:ThreadState.ts_udn_active]
    mov r10, [r11 + UdnTables.class_index]
    mov r11, [r11 + UdnTables.classes]
%endmacro
%macro UDN_CLASS 0
    mov eax, edi
    shr eax, 8
    movzx eax, byte [r10 + rax]     ; which block of 256
    shl eax, 8
    movzx edx, dil
    add eax, edx
    movzx eax, word [r11 + rax*2]
%endmacro

; The code point at rsi, in edi; rsi moves past it.  The bytes are a str's, so
; they are well formed.  Clobbers eax and edx.  %1 = where an ASCII one goes.
%macro UDN_DECODE 1
    movzx edi, byte [rsi]
    inc rsi
    cmp edi, 0x80
    jb %1
    movzx edx, byte [rsi]
    inc rsi
    and edx, 0x3F
    cmp edi, 0xE0
    jae %%longer
    and edi, 0x1F
    shl edi, 6
    or edi, edx
    jmp %%have
%%longer:
    movzx eax, byte [rsi]
    inc rsi
    and eax, 0x3F
    shl edx, 6
    or edx, eax
    cmp edi, 0xF0
    jae %%four
    and edi, 0x0F
    shl edi, 12
    or edi, edx
    jmp %%have
%%four:
    movzx eax, byte [rsi]
    inc rsi
    and eax, 0x3F
    shl edx, 6
    or edx, eax
    and edi, 0x07
    shl edi, 18
    or edi, edx
%%have:
%endmacro

; Hangul, from UAX #15's own names.
SBASE  equ 0xAC00
LBASE  equ 0x1100
VBASE  equ 0x1161
TBASE  equ 0x11A7
LCOUNT equ 19
VCOUNT equ 21
TCOUNT equ 28
NCOUNT equ VCOUNT * TCOUNT          ; 588
SCOUNT equ LCOUNT * NCOUNT          ; 11172

; The growable code-point array the three steps share.
struc UdnBuf
    .data: resq 1                   ; uint32_t *, or 0
    .len:  resq 1
    .cap:  resq 1
endstruc

;; ============================================================================
;; udn_row_for(rdi = a code point) -> rax = the udn_index row, or 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL udn_row_for
    mov r11, [gs:ThreadState.ts_udn_active]
    mov r8, [r11 + UdnTables.index]
    mov r9, [r11 + UdnTables.index_count]
    xor rcx, rcx
.loop:
    cmp rcx, r9
    jae .none
    mov rax, r9
    sub rax, rcx
    shr rax, 1
    add rax, rcx
    mov r10, rax
    imul r10, r10, UDN_ROW
    add r10, r8
    mov edx, [r10 + UDN_ROW_CP]
    cmp edx, edi
    je .found
    jb .go_right
    mov r9, rax
    jmp .loop
.go_right:
    lea rcx, [rax + 1]
    jmp .loop
.found:
    mov rax, r10
    ret
.none:
    xor eax, eax
    ret
END_FUNC udn_row_for

;; ============================================================================
;; udn_compose_pair(rdi = the starter, rsi = the character after it)
;;   -> rax = the composite, or 0
;;
;; Hangul first, because it is not in the table: an L and a V make an LV
;; syllable, and an LV with no trailing consonant plus a T makes an LVT.
;; Everything else is the generated pair table, keyed by (a << 21) | b so that
;; the search compares one number.
;; ============================================================================
DEF_FUNC_BARE_LOCAL udn_compose_pair
    ; L + V
    mov eax, edi
    sub eax, LBASE
    cmp eax, LCOUNT
    jae .not_lv
    mov edx, esi
    sub edx, VBASE
    cmp edx, VCOUNT
    jae .not_lv
    imul eax, eax, VCOUNT
    add eax, edx
    imul eax, eax, TCOUNT
    add eax, SBASE
    ret
.not_lv:
    ; LV + T, only when the syllable has no trailing consonant yet
    mov eax, edi
    sub eax, SBASE
    cmp eax, SCOUNT
    jae .table
    xor edx, edx
    mov r8d, TCOUNT
    div r8d                         ; edx = (cp - SBASE) % TCOUNT
    test edx, edx
    jnz .table
    mov eax, esi
    sub eax, TBASE
    cmp eax, TCOUNT
    jae .table
    test eax, eax
    jz .table                       ; TBASE itself is not a filler
    add eax, edi
    ret

.table:
    mov r10, rdi
    shl r10, 21
    or r10, rsi                     ; the packed key
    mov r11, [gs:ThreadState.ts_udn_active]
    mov r8, [r11 + UdnTables.pairs]
    mov r9, [r11 + UdnTables.pair_count]
    xor rcx, rcx
.loop:
    cmp rcx, r9
    jae .none
    mov rax, r9
    sub rax, rcx
    shr rax, 1
    add rax, rcx
    lea rdx, [rax + rax]        ; x86 scales by 1, 2, 4 or 8; a 16-byte row
    mov rdx, [r8 + rdx*8]       ; is two of the largest
    cmp rdx, r10
    je .found
    jb .go_right
    mov r9, rax
    jmp .loop
.go_right:
    lea rcx, [rax + 1]
    jmp .loop
.found:
    lea rdx, [rax + rax]
    mov rax, [r8 + rdx*8 + 8]
    ret
.none:
    xor eax, eax
    ret
END_FUNC udn_compose_pair

;; ============================================================================
;; udn_buf_push(rdi = UdnBuf*, rsi = a code point) -> rax = 1, or 0 with a
;;   MemoryError pending
;;
;; Doubling, from a first block of 64: the common input is short and the
;; expansion factor of a decomposition is small, so a fixed guess would be
;; wrong in both directions.
;; ============================================================================
UBP_BUF  equ 8
UBP_CP   equ 16
UBP_FRAME equ 32                    ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL udn_buf_push, UBP_FRAME
    mov [rbp - UBP_BUF], rdi
    mov [rbp - UBP_CP], rsi
    mov rax, [rdi + UdnBuf.len]
    cmp rax, [rdi + UdnBuf.cap]
    jb .store

    mov rcx, [rdi + UdnBuf.cap]
    test rcx, rcx
    jnz .double
    mov ecx, 64
    jmp .resize
.double:
    add rcx, rcx
.resize:
    push rcx
    push rcx                        ; twice: rsp stays 16-byte aligned
    mov rdi, [rdi + UdnBuf.data]
    lea rsi, [rcx*4]
    call ap_realloc                 ; a NULL `old` is a plain malloc
    pop rcx
    pop rcx
    test rax, rax
    jz .oom
    mov rdi, [rbp - UBP_BUF]
    mov [rdi + UdnBuf.data], rax
    mov [rdi + UdnBuf.cap], rcx

.store:
    mov rdi, [rbp - UBP_BUF]
    mov rax, [rdi + UdnBuf.len]
    mov rcx, [rdi + UdnBuf.data]
    mov rdx, [rbp - UBP_CP]
    mov [rcx + rax*4], edx
    inc qword [rdi + UdnBuf.len]
    mov eax, 1
    leave
    ret
.oom:
    extern exc_MemoryError_type
    lea rdi, [rel exc_MemoryError_type]
    CSTRING rsi, "out of memory normalizing"
    call set_exception
    xor eax, eax
    leave
    ret
END_FUNC udn_buf_push

;; ============================================================================
;; udn_decompose_cp(rdi = UdnBuf*, rsi = a code point, rdx = 1 for the
;;                  compatibility mapping) -> rax = 1, or 0 with an exception
;;
;; One character's contribution to step 1.  Hangul is computed; everything
;; else is one table row, whose canonical span is used when the compatibility
;; one is empty -- a character with only a canonical mapping has the same
;; decomposition under both.
;; ============================================================================
UDC_BUF  equ 8
UDC_CP   equ 16
UDC_K    equ 24
UDC_PTR  equ 32
UDC_END  equ 40
UDC_FRAME equ 48                    ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL udn_decompose_cp, UDC_FRAME
    mov [rbp - UDC_BUF], rdi
    mov [rbp - UDC_CP], rsi
    mov [rbp - UDC_K], rdx

    ; Hangul: S = SBASE + (L * VCOUNT + V) * TCOUNT + T
    mov eax, esi
    sub eax, SBASE
    cmp eax, SCOUNT
    jae .table
    xor edx, edx
    mov r8d, NCOUNT
    div r8d                         ; eax = L index, edx = remainder
    mov r9d, edx
    add eax, LBASE
    mov [rbp - UDC_PTR], rax        ; L, across the call
    mov eax, r9d
    xor edx, edx
    mov r8d, TCOUNT
    div r8d                         ; eax = V index, edx = T index
    add eax, VBASE
    mov [rbp - UDC_END], rax        ; V
    mov r10d, edx
    push r10
    push r10                        ; twice: rsp stays 16-byte aligned
    mov rdi, [rbp - UDC_BUF]
    mov rsi, [rbp - UDC_PTR]
    call udn_buf_push
    test eax, eax
    jz .hangul_failed
    mov rdi, [rbp - UDC_BUF]
    mov rsi, [rbp - UDC_END]
    call udn_buf_push
    test eax, eax
    jz .hangul_failed
    pop r10
    pop r10
    test r10d, r10d
    jz .ok
    mov rdi, [rbp - UDC_BUF]
    lea rsi, [r10 + TBASE]
    call udn_buf_push
    leave
    ret
.hangul_failed:
    pop r10
    pop r10
    xor eax, eax
    leave
    ret

.table:
    mov rdi, [rbp - UDC_CP]
    call udn_row_for
    test rax, rax
    jz .as_is
    mov r8, rax
    xor ecx, ecx
    cmp qword [rbp - UDC_K], 0
    je .canonical
    mov ecx, [r8 + UDN_ROW_KL]
    test ecx, ecx
    jz .canonical                   ; no compatibility mapping of its own
    mov edx, [r8 + UDN_ROW_KO]
    jmp .have_span
.canonical:
    mov ecx, [r8 + UDN_ROW_CL]
    test ecx, ecx
    jz .as_is
    mov edx, [r8 + UDN_ROW_CO]
.have_span:
    mov rax, [gs:ThreadState.ts_udn_active]
    mov rax, [rax + UdnTables.pool]
    lea rdx, [rax + rdx*4]
    mov [rbp - UDC_PTR], rdx
    lea rcx, [rdx + rcx*4]
    mov [rbp - UDC_END], rcx
.span_loop:
    mov rdx, [rbp - UDC_PTR]
    cmp rdx, [rbp - UDC_END]
    jae .ok
    mov esi, [rdx]
    add qword [rbp - UDC_PTR], 4
    mov rdi, [rbp - UDC_BUF]
    call udn_buf_push
    test eax, eax
    jz .failed
    jmp .span_loop

.as_is:
    mov rdi, [rbp - UDC_BUF]
    mov rsi, [rbp - UDC_CP]
    call udn_buf_push
    leave
    ret
.ok:
    mov eax, 1
    leave
    ret
.failed:
    xor eax, eax
    leave
    ret
END_FUNC udn_decompose_cp

;; ============================================================================
;; udn_reorder(rdi = UdnBuf*) -> nothing
;;
;; Step 2, the canonical ordering algorithm: a STABLE insertion sort by
;; combining class over each run of non-starters.  A starter (class 0) never
;; moves and nothing moves past it, which is what makes the sort local.
;;
;; Stability is the specification, not a choice: three marks of equal class
;; must keep their written order, and an unstable sort changes the string.
;; ============================================================================
DEF_FUNC_BARE_LOCAL udn_reorder
    mov r8, [rdi + UdnBuf.data]
    mov r9, [rdi + UdnBuf.len]
    UDN_CLASS_TABLES
    mov ecx, 1
.outer:
    cmp rcx, r9
    jae .done
    mov edi, [r8 + rcx*4]
    UDN_CLASS
    movzx esi, al
    test esi, esi
    jz .next                        ; a starter never moves
    push rcx
.inner:
    test rcx, rcx
    jz .placed
    mov edi, [r8 + rcx*4 - 4]
    UDN_CLASS
    movzx eax, al
    cmp eax, esi
    jbe .placed                     ; in order, and equal classes do not swap
    mov eax, [r8 + rcx*4]
    mov [r8 + rcx*4], edi
    mov [r8 + rcx*4 - 4], eax
    dec rcx
    jmp .inner
.placed:
    pop rcx
.next:
    inc rcx
    jmp .outer
.done:
    ret
END_FUNC udn_reorder

;; ============================================================================
;; udn_compose(rdi = UdnBuf*) -> nothing
;;
;; Step 3, in place: the array only ever shrinks, so the output index trails
;; the input one and no second buffer is needed.
;;
;; The rule that makes it correct is the BLOCKED test.  A character can fold
;; into the last starter only when nothing between them has a combining class
;; greater than or equal to its own -- otherwise `a` + a class-230 mark + a
;; class-230 mark would compose the second mark into `a` and change what the
;; first one is attached to.
;; ============================================================================
UDK_BUF     equ 8
UDK_LASTCC  equ 16                  ; the class of the last one emitted
UDK_CC      equ 24
UDK_FRAME   equ 24                  ; + 5 pushes = 64, 16-aligned
DEF_FUNC_LOCAL udn_compose, UDK_FRAME
    push rbx                        ; the array
    push r12                        ; the input index
    push r13                        ; the input length
    push r14                        ; the output index
    push r15                        ; the last starter's, in the output, or -1
    mov [rbp - UDK_BUF], rdi
    mov rbx, [rdi + UdnBuf.data]
    mov r13, [rdi + UdnBuf.len]
    xor r12d, r12d
    xor r14d, r14d
    mov r15, -1
    mov qword [rbp - UDK_LASTCC], 0

.loop:
    cmp r12, r13
    jae .done
    mov edi, [rbx + r12*4]
    UDN_CLASS_TABLES
    UDN_CLASS
    movzx ecx, al
    mov [rbp - UDK_CC], rcx
    test eax, CLS_SECOND
    jz .emit
    test r15, r15
    js .emit
    ; Not blocked: either the previous character was a starter, or its class
    ; is strictly below this one's.
    mov rax, [rbp - UDK_LASTCC]
    test rax, rax
    jz .try_compose
    cmp rax, rcx
    jae .emit
.try_compose:
    mov esi, edi
    mov edi, [rbx + r15*4]
    call udn_compose_pair
    test eax, eax
    jz .emit
    mov [rbx + r15*4], eax          ; the starter becomes the composite
    inc r12
    jmp .loop                       ; LASTCC is unchanged: nothing was emitted

.emit:
    mov eax, [rbx + r12*4]
    mov [rbx + r14*4], eax
    mov rcx, [rbp - UDK_CC]
    mov [rbp - UDK_LASTCC], rcx
    test rcx, rcx
    jnz .emit_mark
    mov r15, r14                    ; a new starter to fold into
.emit_mark:
    inc r14
    inc r12
    jmp .loop

.done:
    mov rcx, [rbp - UDK_BUF]
    mov [rcx + UdnBuf.len], r14
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC udn_compose

;; ============================================================================
;; udn_encode(rdi = UdnBuf*) -> rax = PyStrObject*, or 0 with an exception
;;
;; Step 4.  The byte buffer is sized at four per code point, which is UTF-8's
;; maximum and is what a single pass needs: measuring first would walk the
;; array twice to save at most three quarters of a temporary.
;; ============================================================================
UDE_BUF  equ 8
UDE_OUT  equ 16
UDE_FRAME equ 24                    ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL udn_encode, UDE_FRAME
    push rbx
    mov [rbp - UDE_BUF], rdi
    mov rax, [rdi + UdnBuf.len]
    lea rdi, [rax*4 + 8]
    call ap_malloc
    test rax, rax
    jz .oom
    mov rbx, rax
    mov rdi, rax                    ; where the next byte goes
    mov rcx, [rbp - UDE_BUF]
    mov rsi, [rcx + UdnBuf.data]
    mov rcx, [rcx + UdnBuf.len]
    lea rcx, [rsi + rcx*4]          ; one past the last code point

.loop:
    cmp rsi, rcx
    jae .finish
    mov eax, [rsi]
    add rsi, 4
    cmp eax, 0x80
    jae .two
    mov [rdi], al
    inc rdi
    jmp .loop
.two:
    cmp eax, 0x800
    jae .three
    mov edx, eax
    shr edx, 6
    or edx, 0xC0
    mov [rdi], dl
    and eax, 0x3F
    or eax, 0x80
    mov [rdi + 1], al
    add rdi, 2
    jmp .loop
.three:
    cmp eax, 0x10000
    jae .four
    mov edx, eax
    shr edx, 12
    or edx, 0xE0
    mov [rdi], dl
    mov edx, eax
    shr edx, 6
    and edx, 0x3F
    or edx, 0x80
    mov [rdi + 1], dl
    and eax, 0x3F
    or eax, 0x80
    mov [rdi + 2], al
    add rdi, 3
    jmp .loop
.four:
    mov edx, eax
    shr edx, 18
    or edx, 0xF0
    mov [rdi], dl
    mov edx, eax
    shr edx, 12
    and edx, 0x3F
    or edx, 0x80
    mov [rdi + 1], dl
    mov edx, eax
    shr edx, 6
    and edx, 0x3F
    or edx, 0x80
    mov [rdi + 2], dl
    and eax, 0x3F
    or eax, 0x80
    mov [rdi + 3], al
    add rdi, 4
    jmp .loop

.finish:
    mov rsi, rdi
    sub rsi, rbx
    mov rdi, rbx
    call str_new_heap
    mov [rbp - UDE_OUT], rax
    mov rdi, rbx
    call ap_free
    mov rax, [rbp - UDE_OUT]
    pop rbx
    leave
    ret
.oom:
    lea rdi, [rel exc_MemoryError_type]
    CSTRING rsi, "out of memory normalizing"
    call set_exception
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC udn_encode

;; ============================================================================
;; udn_normalize_str(rdi = PyStrObject*, esi = compatibility, edx = compose)
;;   -> rax = a new PyStrObject*, or 0 with an exception pending
;;
;; The whole of UAX #15 for one string.  One whose characters all lack this
;; form's CLS_ flag is in the form already, and is handed straight back with a
;; reference of its own, as CPython does.  That is every ASCII string, and most
;; others for NFC.
;; ============================================================================
UNS_STR   equ 8
UNS_K     equ 16
UNS_C     equ 24
; The struct goes LAST and its offset is derived, not picked: a hand-chosen
; one silently overlaps the scalars above it the first time UdnBuf grows, and
; the symptom is one field reading as garbage.
UNS_BUF   equ 24 + UdnBuf_size
UNS_FRAME equ UNS_BUF               ; + 4 pushes = 80, 16-aligned
DEF_FUNC_LOCAL udn_normalize_str, UNS_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov [rbp - UNS_STR], rdi
    mov [rbp - UNS_K], rsi
    mov [rbp - UNS_C], rdx

    ; ASCII is already normalized in all four forms.
    mov rax, [rdi + PyStrObject.ob_size]
    cmp rax, [rdi + PyStrObject.ob_length]
    je .as_it_is

    mov r14d, CLS_NFD               ; what makes a character need step 1
    test esi, esi
    jz .have_step1
    mov r14d, CLS_NFKD
.have_step1:
    mov ecx, r14d                   ; and what makes the string need anything
    test edx, edx
    jz .have_form
    shl ecx, 2                      ; CLS_NFD -> CLS_NFC, and the K pair
.have_form:
    lea rsi, [rdi + PyStrObject.data]
    lea r13, [rsi + rax]            ; one past the last byte
    mov r12, rsi
    UDN_CLASS_TABLES
.check:
    cmp rsi, r13
    jae .as_it_is
    UDN_DECODE .check
    UDN_CLASS
    test eax, ecx
    jz .check
    jmp .general

.as_it_is:
    mov rdi, rbx
    call obj_incref
    mov rax, rbx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.general:
    lea rbx, [rbp - UNS_BUF]
    mov qword [rbx + UdnBuf.data], 0
    mov qword [rbx + UdnBuf.len], 0
    mov qword [rbx + UdnBuf.cap], 0

    ; Step 1, walking the UTF-8 directly: str_cp_at would re-scan from the
    ; start for every index, which is quadratic on exactly the strings that
    ; reach here.
.decode_loop:
    cmp r12, r13
    jae .decoded
    mov rsi, r12
    UDN_DECODE .decode_ascii
    mov r12, rsi
    UDN_CLASS_TABLES
    UDN_CLASS
    test eax, r14d
    jnz .decompose
    jmp .plain
.decode_ascii:
    mov r12, rsi
.plain:
    mov rax, [rbx + UdnBuf.len]
    cmp rax, [rbx + UdnBuf.cap]
    jae .decompose                  ; full: udn_buf_push has to grow it
    mov rcx, [rbx + UdnBuf.data]
    mov [rcx + rax*4], edi
    inc rax
    mov [rbx + UdnBuf.len], rax
    jmp .decode_loop
.decompose:
    mov esi, edi
    mov rdi, rbx
    mov rdx, [rbp - UNS_K]
    call udn_decompose_cp
    test eax, eax
    jz .failed
    jmp .decode_loop

.decoded:
    mov rdi, rbx
    call udn_reorder
    cmp qword [rbp - UNS_C], 0
    je .encode
    mov rdi, rbx
    call udn_compose
.encode:
    mov rdi, rbx
    call udn_encode
    push rax
    push rax                        ; twice: rsp stays 16-byte aligned
    mov rdi, [rbx + UdnBuf.data]
    test rdi, rdi
    jz .no_free
    call ap_free
.no_free:
    pop rax
    pop rcx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.failed:
    mov rdi, [rbx + UdnBuf.data]
    test rdi, rdi
    jz .no_free2
    call ap_free
.no_free2:
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC udn_normalize_str

section .data
align 8
;; The current database: unicodenorm_tables.asm, generated from the running
;; CPython's own unicodedata.
global udn_tables_current
udn_tables_current:
    dq udn_index, 0, udn_pool, udn_pairs, 0, udn_class_index, udn_classes
    dq udn_raw_index, 0, udn_raw_pool, udn_tags

;; The frozen Unicode 3.2 copy: ucd32_tables.asm, generated from the running
;; CPython's own unicodedata.ucd_3_2_0.
global udn_tables_ucd32
udn_tables_ucd32:
    dq ucd32_index, 0, ucd32_pool, udn_pairs, 0, ucd32_class_index, ucd32_classes
    dq ucd32_raw_index, 0, ucd32_raw_pool, ucd32_tags

section .text

extern ucd32_index
extern ucd32_index_count
extern ucd32_pool
extern ucd32_class_index
extern ucd32_classes
extern ucd32_raw_index
extern ucd32_raw_count
extern ucd32_raw_pool
extern ucd32_tags

;; ============================================================================
;; udn_select(rdi = a UdnTables*) -> nothing: the lookups now read that
;;   database
;;
;; The counts are filled in here rather than in the table literals above,
;; because a `dq` of a symbol's CONTENTS is not something NASM can write: the
;; counts live in the generated files as words, not as addresses.  Doing it on
;; every call is a few loads and stores against a binary search over
;; thousands of rows.
;; ============================================================================
DEF_FUNC_BARE_LOCAL udn_select
    mov [gs:ThreadState.ts_udn_active], rdi
    cmp qword [rdi + UdnTables.index_count], 0
    jne .done
    CMP_SYM rdi, udn_tables_current
    jne .ucd32
    mov rax, [rel udn_pair_count]
    mov [rdi + UdnTables.pair_count], rax
    mov rax, [rel udn_raw_count]
    mov [rdi + UdnTables.raw_count], rax
    mov rax, [rel udn_index_count]
    mov [rdi + UdnTables.index_count], rax
    ret
.ucd32:
    mov rax, [rel udn_pair_count]
    mov [rdi + UdnTables.pair_count], rax
    mov rax, [rel ucd32_raw_count]
    mov [rdi + UdnTables.raw_count], rax
    mov rax, [rel ucd32_index_count]
    mov [rdi + UdnTables.index_count], rax
.done:
    ret
END_FUNC udn_select

;; udn_normalize_identifier(rdi = str) -> owned NFKC str, or 0 on error
;; Source identifiers always use the current Unicode tables, including after
;; a call through unicodedata.ucd_3_2_0.
DEF_FUNC udn_normalize_identifier, 8
    push rbx
    mov rbx, rdi
    lea rdi, [rel udn_tables_current]
    call udn_select
    mov rdi, rbx
    mov esi, 1
    mov edx, 1
    call udn_normalize_str
    pop rbx
    leave
    ret
END_FUNC udn_normalize_identifier

;; ============================================================================
;; unicodedata_normalize(args, nargs) -> rax = a Value
;;   -- unicodedata.normalize(form, unistr)
;;
;; The form decides two flags and nothing else, which is why one driver serves
;; all four: compatibility chooses which decomposition span to read, and
;; compose says whether step 3 runs.
;; ============================================================================
global unicodedata_normalize
DEF_FUNC_BARE unicodedata_normalize
    lea rax, [rel udn_tables_current]
    mov [gs:ThreadState.ts_udn_pending_tables], rax
    jmp udn_normalize_body
END_FUNC unicodedata_normalize

;; ============================================================================
;; ucd32_normalize(args, nargs) -> rax = a Value
;;   -- unicodedata.ucd_3_2_0.normalize(form, unistr)
;; ============================================================================
global ucd32_normalize
DEF_FUNC_BARE ucd32_normalize
    lea rax, [rel udn_tables_ucd32]
    mov [gs:ThreadState.ts_udn_pending_tables], rax
    jmp udn_normalize_body
END_FUNC ucd32_normalize

;; ============================================================================
;; udn_normalize_body(rdi = args, rsi = nargs) -> rax = a Value
;; Fails: 0
;;
;; The shared body.  The two names above are bare thunks that JUMP here, so
;; this function's own prologue is the only one and the call's alignment is
;; untouched; each names a database and nothing else.
;; ============================================================================
DEF_FUNC_LOCAL udn_normalize_body
    cmp rsi, 2
    jne .arity
    mov rax, [rdi]                      ; the form
    mov r10, [rdi + ARG1]                  ; the string
    V_TEST_PTR rax, rcx
    ja .bad_form
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, str_type
    je .form_is_str
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_form
.form_is_str:

    V_TEST_PTR r10, rcx
    ja .bad_str
    mov rcx, [r10 + PyObject.ob_type]
    IS_TYPE rcx, str_type
    je .arg_is_str
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_str
.arg_is_str:

    ; "NFC", "NFD", "NFKC", "NFKD" -- four short names, so the test is the
    ; bytes rather than a table.
    lea rcx, [rax + PyStrObject.data]
    mov rdx, [rax + PyStrObject.ob_size]
    cmp byte [rcx], 'N'
    jne .bad_name
    cmp byte [rcx + 1], 'F'
    jne .bad_name
    cmp rdx, 3
    je .three_letter
    cmp rdx, 4
    jne .bad_name
    cmp byte [rcx + 2], 'K'
    jne .bad_name
    mov esi, 1                          ; compatibility
    movzx r8d, byte [rcx + 3]
    jmp .have_kind
.three_letter:
    xor esi, esi
    movzx r8d, byte [rcx + 2]
.have_kind:
    xor edx, edx
    cmp r8b, 'D'
    je .have_form
    cmp r8b, 'C'
    jne .bad_name
    mov edx, 1                          ; compose
.have_form:
    push rdx
    push rsi
    mov rdi, [gs:ThreadState.ts_udn_pending_tables]
    call udn_select
    pop rsi
    pop rdx
    mov rdi, r10
    call udn_normalize_str
    test rax, rax
    jz .propagate
    leave
    ret

.propagate:
    RET_NULL
    leave
    ret
.bad_name:
    FAIL exc_ValueError_type, "invalid normalization form", .propagate
.bad_form:
    FAIL exc_TypeError_type, "normalize() argument 1 must be str", .propagate
.bad_str:
    FAIL exc_TypeError_type, "normalize() argument 2 must be str", .propagate
.arity:
    FAIL exc_TypeError_type, "normalize() takes exactly 2 arguments", .propagate
END_FUNC udn_normalize_body

;; ============================================================================
;; unicodedata_is_normalized(args, nargs) -> rax = a Value
;;   -- unicodedata.is_normalized(form, unistr)
;;
;; Normalise and compare.  CPython's quick check is inside the first half
;; here: a string whose characters settle the question comes straight back.
;; ============================================================================
INZ_STR   equ 8
INZ_OUT   equ 16
INZ_FN    equ 24            ; which database's normalize to ask
INZ_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
global unicodedata_is_normalized
DEF_FUNC_BARE unicodedata_is_normalized
    lea rax, [rel unicodedata_normalize]
    jmp udn_is_normalized_body
END_FUNC unicodedata_is_normalized

;; ============================================================================
;; ucd32_is_normalized(args, nargs) -> rax = a Value
;;   -- unicodedata.ucd_3_2_0.is_normalized(form, unistr)
;; ============================================================================
global ucd32_is_normalized
DEF_FUNC_BARE ucd32_is_normalized
    lea rax, [rel ucd32_normalize]
    jmp udn_is_normalized_body
END_FUNC ucd32_is_normalized

;; ============================================================================
;; udn_is_normalized_body(rdi = args, rsi = nargs, rax = the normalize thunk
;;   for this database) -> rax = a Value
;; Fails: 0
;;
;; The shared body, as normalize and decomposition each have one.
;; ============================================================================
DEF_FUNC_LOCAL udn_is_normalized_body, INZ_FRAME
    mov [rbp - INZ_FN], rax
    cmp rsi, 2
    jne .inz_arity
    mov r10, [rdi + ARG1]              ; the string, checked by the shared body
    mov [rbp - INZ_STR], r10
    ; Through the THUNK, not the shared body: the thunk is what names the
    ; database, and entering the body directly left udn_pending_tables holding
    ; whatever was there last -- zero on the first call, which udn_select then
    ; wrote through.
    call [rbp - INZ_FN]             ; the form is parsed and refused there
    test rax, rax
    jz .inz_propagate
    mov [rbp - INZ_OUT], rax

    ; Equal as STRINGS, not as objects: the ASCII fast path hands the input
    ; straight back, but a non-ASCII string that was already normal comes back
    ; as a new object with the same characters.  Same byte length and same
    ; bytes is the whole test -- both are UTF-8 and both are well formed.
    mov rsi, [rbp - INZ_STR]
    mov rdx, [rax + PyStrObject.ob_size]
    cmp rdx, [rsi + PyStrObject.ob_size]
    jne .inz_release_false
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rsi + PyStrObject.data]
    extern ap_memcmp
    call ap_memcmp
    push rax
    push rax                        ; twice: rsp stays 16-byte aligned
    mov rdi, [rbp - INZ_OUT]
    call obj_decref
    pop rax
    pop rcx
    test eax, eax
    jnz .inz_false
    jmp .inz_true

.inz_release_false:
    mov rdi, [rbp - INZ_OUT]
    call obj_decref
    jmp .inz_false
.inz_true:
    lea rax, [rel bool_true]
    jmp .inz_out
.inz_false:
    lea rax, [rel bool_false]
.inz_out:
    INCREF rax
    leave
    ret

.inz_propagate:
    RET_NULL
    leave
    ret
.inz_arity:
    FAIL exc_TypeError_type, "is_normalized() takes exactly 2 arguments", .inz_propagate
END_FUNC udn_is_normalized_body

;; ============================================================================
;; udn_raw_row_for(rdi = a code point) -> rax = the udn_raw_index row, or 0
;; ============================================================================
UDN_RAW_ROW    equ 16
UDN_RAW_CP     equ 0
UDN_RAW_TAG    equ 4
UDN_RAW_OFF    equ 8
UDN_RAW_LEN    equ 12
DEF_FUNC_BARE_LOCAL udn_raw_row_for
    mov r11, [gs:ThreadState.ts_udn_active]
    mov r8, [r11 + UdnTables.raw_index]
    mov r9, [r11 + UdnTables.raw_count]
    xor rcx, rcx
.loop:
    cmp rcx, r9
    jae .none
    mov rax, r9
    sub rax, rcx
    shr rax, 1
    add rax, rcx
    lea rdx, [rax + rax]        ; as above: two 8-byte steps for a 16-byte row
    mov edx, [r8 + rdx*8 + UDN_RAW_CP]
    cmp edx, edi
    je .found
    jb .go_right
    mov r9, rax
    jmp .loop
.go_right:
    lea rcx, [rax + 1]
    jmp .loop
.found:
    lea rdx, [rax + rax]
    lea rax, [r8 + rdx*8]
    ret
.none:
    xor eax, eax
    ret
END_FUNC udn_raw_row_for

;; ============================================================================
;; unicodedata_decomposition(args, nargs) -> rax = a Value
;;   -- unicodedata.decomposition(chr)
;;
;; The mapping as the UCD writes it: "0041 0300" for a canonical one,
;; "<noBreak> 0020" for a tagged one, and the empty string when there is none.
;; It is the RAW mapping, one level deep and with the tag it was written with
;; -- which the fully expanded table cannot give back, so a second index
;; carries it.  Sixteen tags, and "<compat>" is only one of them.
;;
;; A Hangul syllable answers the EMPTY string, which is what CPython does: its
;; decomposition is arithmetic rather than a UCD mapping, and `decomposition()`
;; reports only what the file carries.  `normalize()` still decomposes one --
;; the two questions are not the same.
;; ============================================================================
UDD_LEN   equ 8
UDD_CP    equ 16
UDD_TEXT  equ 192                   ; room for a tag and eighteen fields
UDD_FRAME equ 192                   ; + 2 pushes = 208, 16-aligned
global unicodedata_decomposition
DEF_FUNC_BARE unicodedata_decomposition
    lea rax, [rel udn_tables_current]
    mov [gs:ThreadState.ts_udn_pending_tables], rax
    jmp udn_decomposition_body
END_FUNC unicodedata_decomposition

;; ============================================================================
;; ucd32_decomposition(args, nargs) -> rax = a Value
;;   -- unicodedata.ucd_3_2_0.decomposition(chr)
;; ============================================================================
global ucd32_decomposition
DEF_FUNC_BARE ucd32_decomposition
    lea rax, [rel udn_tables_ucd32]
    mov [gs:ThreadState.ts_udn_pending_tables], rax
    jmp udn_decomposition_body
END_FUNC ucd32_decomposition

;; ============================================================================
;; udn_decomposition_body(rdi = args, rsi = nargs) -> rax = a Value
;; Fails: 0
;;
;; The shared body, as normalize has one: the two names above are bare thunks
;; that JUMP here and differ only in which database they name.
;; ============================================================================
DEF_FUNC_LOCAL udn_decomposition_body, UDD_FRAME
    push rbx
    push r12
    push rdi
    push rsi
    mov rdi, [gs:ThreadState.ts_udn_pending_tables]
    call udn_select
    pop rsi
    pop rdi
    cmp rsi, 1
    jne .arity
    mov rdi, [rdi]
    call ud_one_codepoint_ext
    cmp rax, -1
    je .type
    mov [rbp - UDD_CP], rax
    mov qword [rbp - UDD_LEN], 0

    mov rdi, [rbp - UDD_CP]
    call udn_raw_row_for
    test rax, rax
    jz .finish                      ; no mapping: the empty string
    mov rbx, rax
    mov eax, [rbx + UDN_RAW_TAG]
    mov rcx, [gs:ThreadState.ts_udn_active]
    mov rcx, [rcx + UdnTables.tags]
    mov rsi, [rcx + rax*8]          ; "" or "<noBreak> ", with its own space
    call .udd_append_cstr

    xor r12d, r12d
.field_loop:
    cmp r12d, [rbx + UDN_RAW_LEN]
    jae .finish
    test r12d, r12d
    jz .no_space
    CSTRING rsi, " "
    call .udd_append_cstr
.no_space:
    mov eax, [rbx + UDN_RAW_OFF]
    add eax, r12d
    mov rcx, [gs:ThreadState.ts_udn_active]
    mov rcx, [rcx + UdnTables.raw_pool]
    mov edi, [rcx + rax*4]
    call .udd_append_hex
    inc r12d
    jmp .field_loop

.finish:
    lea rdi, [rbp - UDD_TEXT]
    mov rsi, [rbp - UDD_LEN]
    call str_new_heap
    pop r12
    pop rbx
    leave
    ret

;; Two bare helpers sharing this frame through UDD_TEXT and UDD_LEN: neither
;; allocates and neither can fail, because the buffer is sized for the longest
;; mapping the UCD carries.  They preserve rbx and r12, which the loops above
;; hold across them.
.udd_append_cstr:
    movzx eax, byte [rsi]
    test al, al
    jz .uac_done
    mov rdx, [rbp - UDD_LEN]
    mov [rbp + rdx - UDD_TEXT], al
    inc qword [rbp - UDD_LEN]
    inc rsi
    jmp .udd_append_cstr
.uac_done:
    ret

.udd_append_hex:
    ; At least four digits, upper case, as the UCD writes them.
    mov r10d, 12
    cmp edi, 0x10000
    jb .uah_loop
    mov r10d, 16
    cmp edi, 0x100000
    jb .uah_loop
    mov r10d, 20
.uah_loop:
    mov eax, edi
    mov ecx, r10d
    shr eax, cl
    and eax, 0xF
    cmp al, 10
    jb .uah_digit
    add al, 'A' - 10
    jmp .uah_store
.uah_digit:
    add al, '0'
.uah_store:
    mov rdx, [rbp - UDD_LEN]
    mov [rbp + rdx - UDD_TEXT], al
    inc qword [rbp - UDD_LEN]
    sub r10d, 4
    jns .uah_loop
    ret

.type:
    SET_EXC exc_TypeError_type, "decomposition() argument must be a unicode character"
    jmp .fail
.arity:
    SET_EXC exc_TypeError_type, "decomposition() takes exactly 1 argument"
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC udn_decomposition_body

;; ============================================================================
;; ud_one_codepoint_ext(rdi = a Value) -> rax = the code point, or -1
;;
;; unicodedata.asm's own ud_one_codepoint is file-local; this is the same test
;; for this file, and it also answers for a Hangul syllable, which
;; decomposition() has to handle without a table row.
;; ============================================================================
extern str_cp_at
DEF_FUNC_LOCAL ud_one_codepoint_ext
    V_TEST_PTR rdi, rax
    ja .no
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .is_str
    ; A str SUBCLASS is a str: CPython's unicode converter accepts one, and an
    ; exact ob_type compare refused every entry point here for it.
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .no
.is_str:
    cmp qword [rdi + PyStrObject.ob_length], 1
    jne .no
    xor esi, esi
    call str_cp_at
    leave
    ret
.no:
    mov rax, -1
    leave
    ret
END_FUNC ud_one_codepoint_ext
