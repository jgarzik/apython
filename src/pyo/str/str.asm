; pyo/str.asm - String type
; Phase 8: full string operations

%include "macros.inc"
%include "object.inc"

extern mem_fits
extern dict_get

;; ============================================================================
;; CP_ADVANCE base, size, cursor, scratch1, scratch2, scratch3
;;
;; The body of str_cp_width, inline: `cursor` moves to the start of the next
;; code point.  Same answer, malformed UTF-8 included -- the declared width of
;; the lead byte, clamped by the end of the string and by the first byte that
;; is not a continuation.
;;
;; The three walks that use it made one CALL per code point, and the call with
;; its argument shuffling was about half the work.  They are still O(n) per
;; index -- `s[i]` over a non-ASCII string walks from byte 0, so a loop over
;; one is quadratic.  Making it O(1) would require a cursor on the string
;; object itself, which is a layout change.
;;
;; Every operand must be a 64-bit register: the byte tests are written in the
;; 32-bit form because a macro parameter cannot take a size suffix.
;; ============================================================================
%macro CP_ADVANCE 6             ; %1 base, %2 size, %3 cursor, %4-%6 scratch
    movzx %4, byte [%1 + %3]
    cmp %4, 0xc0
    jb %%one                    ; ASCII, or a continuation with no lead
    mov %5, 2
    cmp %4, 0xe0
    jb %%have
    mov %5, 3
    cmp %4, 0xf0
    jb %%have
    mov %5, 4
    cmp %4, 0xf8
    jb %%have
%%one:
    inc %3
    jmp %%done
%%have:
    ; Clamp to the bytes that are left...
    mov %6, %2
    sub %6, %3
    cmp %5, %6
    jle %%scan
    mov %5, %6
%%scan:
    ; ...and to the first byte that is not a continuation: a sequence cut
    ; short is not one code point.
    mov %6, 1
%%cont:
    cmp %6, %5
    jge %%take
    mov %4, %3
    add %4, %6
    movzx %4, byte [%1 + %4]
    and %4, 0xc0
    cmp %4, 0x80
    jne %%take
    inc %6
    jmp %%cont
%%take:
    add %3, %6
%%done:
%endmacro

extern ap_malloc
extern ap_free
extern ap_strlen
extern ap_memcmp
extern ap_memcpy
extern ap_strcmp
extern exc_IndexError_type
extern exc_TypeError_type
extern obj_as_index_seq
extern exc_OverflowError_type
extern exc_MemoryError_type
extern slice_type
extern slice_indices
extern type_type
; the `%` operator, now pyo/str_mod.asm
extern str_mod


;; ============================================================================
;; str_cp_width(rdi = bytes, rsi = byte length, rdx = offset) -> rax = width
;;
;; How many bytes the code point starting at `offset` occupies.  Every walk
;; over a string has to agree on this or the two index spaces drift apart: a
;; lead byte whose continuation bytes are missing, or a stray continuation byte
;; with no lead, is one code point of one byte, so a string that is not valid
;; UTF-8 has exactly as many code points as it has bytes and behaves the way it
;; did before there were two lengths at all.  bytes.decode() does not validate,
;; so such a string is reachable.
;; ============================================================================
DEF_FUNC_BARE str_cp_width
    movzx ecx, byte [rdi + rdx]
    cmp cl, 0x80
    jb .one                         ; ASCII
    cmp cl, 0xc0
    jb .one                         ; a continuation byte with no lead
    mov eax, 2
    cmp cl, 0xe0
    jb .have_width
    mov eax, 3
    cmp cl, 0xf0
    jb .have_width
    mov eax, 4
    cmp cl, 0xf8
    jb .have_width
    jmp .one                        ; 0xf8..0xff is not a lead byte

.have_width:
    ; Truncate at the end of the string, or at the first byte that is not a
    ; continuation -- a sequence that was cut short is not one code point.
    mov r8, rsi
    sub r8, rdx                     ; bytes remaining
    cmp rax, r8
    jle .check_cont
    mov rax, r8
.check_cont:
    mov r9d, 1
.cont_loop:
    cmp r9, rax
    jge .done
    lea r10, [rdx + r9]
    movzx ecx, byte [rdi + r10]
    and cl, 0xc0
    cmp cl, 0x80
    jne .truncate
    inc r9
    jmp .cont_loop
.truncate:
    mov rax, r9
.done:
    ret
.one:
    mov eax, 1
    ret
END_FUNC str_cp_width

;; ============================================================================
;; str_count_codepoints(rdi = bytes, rsi = byte length) -> rax = code points
;;
;; Runs on every string creation -- str_new_heap and str_from_cstr_heap both
;; call str_set_length -- so every slice, concat, repr and format pays it.  The
;; walk below issues a call per code point; for ASCII, which is nearly all of
;; them, the answer is just the byte count.  Establish that first, eight bytes
;; at a time, and only fall into the walk when a byte >= 0x80 turns up.
;;
;; str_byte_to_cp and str_cp_offset already had this short-circuit
;; (`cmp ob_size, ob_length`); it was never applied to the function that
;; *establishes* ob_length, which is the one that cannot assume it.
;; ============================================================================
DEF_FUNC_BARE_LOCAL str_count_codepoints
    ; --- ASCII probe: no high bit anywhere means one code point per byte ---
    mov rax, rdi
    mov rcx, rsi
    cmp rcx, 16
    jb .ascii_word_setup
.ascii_vec:
    movdqu xmm0, [rax]
    pmovmskb edx, xmm0              ; one bit per byte, from its high bit
    test edx, edx
    jnz .walk_setup
    add rax, 16
    sub rcx, 16
    cmp rcx, 16
    jae .ascii_vec

.ascii_word_setup:
    mov rdx, 0x8080808080808080
.ascii_word:
    cmp rcx, 8
    jb .ascii_tail
    test rdx, [rax]
    jnz .walk_setup
    add rax, 8
    sub rcx, 8
    jmp .ascii_word
.ascii_tail:
    test rcx, rcx
    jz .all_ascii
    test byte [rax], 0x80
    jnz .walk_setup
    inc rax
    dec rcx
    jmp .ascii_tail
.all_ascii:
    mov rax, rsi                    ; one code point per byte
    ret

.walk_setup:
    ; Not ASCII.  Count code points matching str_cp_width on ALL byte sequences
    ; (including malformed UTF-8):
    ; - Prefix [rdi .. rax) is already verified ASCII (1 code point per byte).
    ; - For >= 16 remaining bytes, run a pure-SSE2 16-byte loop that sums
    ;   non-continuation bytes via pcmpgtb/psubb/psadbw (no popcnt) while
    ;   verifying via 16-bit bitmasks that every continuation byte is covered
    ;   by a valid preceding 2/3/4-byte lead.  Any stray/excess continuation
    ;   byte falls back to the exact scalar state machine from rdi.
    mov r8, rax
    sub r8, rdi                     ; r8 = code points in verified ASCII prefix
    cmp rcx, 16
    jb .utf8_tail_rem0

    push rbx
    push r12
    push r13
    push r14

    mov edx, 0xBFBFBFBF             ; -65 signed: signed > -65 <=> non-cont
    movd xmm1, edx
    pshufd xmm1, xmm1, 0
    mov edx, 0x80808080             ; XOR bias to map unsigned -> signed order
    movd xmm2, edx
    pshufd xmm2, xmm2, 0
    mov edx, 0x3F3F3F3F             ; (0xBF ^ 0x80): > 0x3F <=> u8 >= 0xC0
    movd xmm3, edx
    pshufd xmm3, xmm3, 0
    mov edx, 0x5F5F5F5F             ; (0xDF ^ 0x80): > 0x5F <=> u8 >= 0xE0
    movd xmm4, edx
    pshufd xmm4, xmm4, 0
    mov edx, 0x6F6F6F6F             ; (0xEF ^ 0x80): > 0x6F <=> u8 >= 0xF0
    movd xmm5, edx
    pshufd xmm5, xmm5, 0
    mov edx, 0x77777777             ; (0xF7 ^ 0x80): > 0x77 <=> u8 >= 0xF8
    movd xmm6, edx
    pshufd xmm6, xmm6, 0
    pxor xmm7, xmm7                 ; 16-lane uint8 non-cont accumulator
    pxor xmm8, xmm8                 ; zero for psadbw
    xor r9d, r9d                    ; carry bits from previous chunk (bits 0..5)

.utf8_outer:
    mov r14, rcx
    shr r14, 4                      ; remaining 16-byte chunks
    cmp r14, 255
    jbe .utf8_batch
    mov r14d, 255
.utf8_batch:
    mov rdx, r14
    shl rdx, 4
    sub rcx, rdx                    ; remaining bytes after this batch
.utf8_vec:
    movdqu xmm0, [rax]
    movdqa xmm9, xmm0
    pcmpgtb xmm9, xmm1              ; 0xFF where non-cont, 0x00 where 0x80..0xBF
    psubb xmm7, xmm9                ; accumulate +1 per non-cont lane (<= 255)
    pmovmskb edx, xmm9
    not edx
    and edx, 0xFFFF                 ; edx = cont_mask

    pxor xmm0, xmm2                 ; unsigned-ordered signed bytes
    movdqa xmm9, xmm0
    pcmpgtb xmm9, xmm6              ; u8 >= 0xF8 (invalid leads)
    pmovmskb r11d, xmm9
    not r11d                        ; ~ge_f8

    movdqa xmm9, xmm0
    pcmpgtb xmm9, xmm3              ; u8 >= 0xC0
    pmovmskb r10d, xmm9
    and r10d, r11d                  ; r10d = lead2plus (0xC0..0xF7)

    movdqa xmm9, xmm0
    pcmpgtb xmm9, xmm4              ; u8 >= 0xE0
    pmovmskb ebx, xmm9
    and ebx, r11d                   ; ebx = lead3plus (0xE0..0xF7)

    movdqa xmm9, xmm0
    pcmpgtb xmm9, xmm5              ; u8 >= 0xF0
    pmovmskb r12d, xmm9
    and r12d, r11d                  ; r12d = lead4 (0xF0..0xF7)

    ; Carry bit layout in r9d:
    ;   bit 0: carry_l2   bit 1: carry_l3   bit 2: carry_c1_3
    ;   bit 3: carry_l4   bit 4: carry_c1_4 bit 5: carry_c2_4
    mov r11d, r9d
    and r11d, 1
    lea r11d, [r11d + r10d*2]       ; allowed = a1
    shr r10d, 15                    ; r10d = next_carries (bit 0 = next carry_l2)

    mov r13d, r9d
    shr r13d, 1
    and r13d, 1                     ; carry_l3
    lea r13d, [r13d + ebx*2]
    and r13d, edx                   ; r13d = c1_3
    shr ebx, 15
    shl ebx, 1
    or r10d, ebx                    ; bit 1 = next carry_l3
    mov ebx, r9d
    shr ebx, 2
    and ebx, 1                      ; carry_c1_3
    lea ebx, [ebx + r13d*2]         ; a2
    or r11d, ebx                    ; allowed |= a2
    shr r13d, 15
    shl r13d, 2
    or r10d, r13d                   ; bit 2 = next carry_c1_3

    mov r13d, r9d
    shr r13d, 3
    and r13d, 1                     ; carry_l4
    lea r13d, [r13d + r12d*2]
    and r13d, edx                   ; r13d = c1_4
    shr r12d, 15
    shl r12d, 3
    or r10d, r12d                   ; bit 3 = next carry_l4
    mov ebx, r9d
    shr ebx, 4
    and ebx, 1                      ; carry_c1_4
    lea ebx, [ebx + r13d*2]
    and ebx, edx                    ; ebx = c2_4
    shr r13d, 15
    shl r13d, 4
    or r10d, r13d                   ; bit 4 = next carry_c1_4
    mov r13d, r9d
    shr r13d, 5
    and r13d, 1                     ; carry_c2_4
    lea r13d, [r13d + ebx*2]        ; a3
    or r11d, r13d                   ; allowed |= a3
    shr ebx, 15
    shl ebx, 5
    or r10d, ebx                    ; bit 5 = next carry_c2_4

    not r11d
    test edx, r11d                  ; any continuation byte not allowed by a lead?
    jnz .utf8_malformed
    mov r9d, r10d                   ; commit next_carries
    add rax, 16
    dec r14
    jnz .utf8_vec

    psadbw xmm7, xmm8
    movq rdx, xmm7
    psrldq xmm7, 8
    movq r10, xmm7
    add r8, rdx
    add r8, r10
    pxor xmm7, xmm7
    cmp rcx, 16
    jae .utf8_outer

    pop r14
    pop r13
    pop r12
    pop rbx

    ; Convert end-of-vector carry bits in r9d to remaining continuation budget (0..3).
    xor edx, edx
    test r9d, 1 << 3                ; carry_l4 -> 3
    jnz .utf8_rem3
    test r9d, (1 << 4) | (1 << 1)   ; carry_c1_4 or carry_l3 -> 2
    jnz .utf8_rem2
    test r9d, r9d                   ; carry_l2, carry_c1_3, or carry_c2_4 -> 1
    setnz dl
    mov r9d, edx
    jmp .utf8_tail
.utf8_rem3:
    mov r9d, 3
    jmp .utf8_tail
.utf8_rem2:
    mov r9d, 2
    jmp .utf8_tail

.utf8_malformed:
    pop r14
    pop r13
    pop r12
    pop rbx
    ; Re-walk entire buffer with the exact scalar state machine matching str_cp_width.
    mov rax, rdi
    mov rcx, rsi
    xor r8d, r8d
.utf8_tail_rem0:
    xor r9d, r9d                    ; rem = 0 expected continuation bytes
.utf8_tail:
    test rcx, rcx
    jz .utf8_done
    test r9d, r9d
    jz .utf8_tail_step
.utf8_tail_drain_rem:
    cmp byte [rax], -65             ; signed <= -65 <=> 0x80..0xBF continuation
    jg .utf8_tail_step
    inc rax
    dec rcx
    jz .utf8_done
    dec r9d
    jnz .utf8_tail_drain_rem
.utf8_tail_step:
    movzx edx, byte [rax]
    inc r8                          ; count 1 code point per step
    cmp dl, 0xC0
    jb .utf8_t_1                    ; ASCII (0x00..0x7F) or stray cont (0x80..0xBF)
    cmp dl, 0xE0
    jb .utf8_t_2                    ; 2-byte lead (0xC0..0xDF)
    cmp dl, 0xF0
    jb .utf8_t_3                    ; 3-byte lead (0xE0..0xEF)
    cmp dl, 0xF8
    jae .utf8_t_1                   ; invalid lead (0xF8..0xFF): 1 byte
    ; 4-byte lead (0xF0..0xF7): consume up to 3 continuation bytes
    cmp rcx, 2
    jb .utf8_done
    cmp byte [rax + 1], -65
    jg .utf8_t_1
    cmp rcx, 3
    jb .utf8_done
    cmp byte [rax + 2], -65
    jg .utf8_t_adv2
    cmp rcx, 4
    jb .utf8_done
    cmp byte [rax + 3], -65
    jg .utf8_t_adv3
    add rax, 4
    sub rcx, 4
    jnz .utf8_tail_step
    jmp .utf8_done
.utf8_t_3:
    cmp rcx, 2
    jb .utf8_done
    cmp byte [rax + 1], -65
    jg .utf8_t_1
    cmp rcx, 3
    jb .utf8_done
    cmp byte [rax + 2], -65
    jg .utf8_t_adv2
.utf8_t_adv3:
    add rax, 3
    sub rcx, 3
    jnz .utf8_tail_step
    jmp .utf8_done
.utf8_t_2:
    cmp rcx, 2
    jb .utf8_done
    cmp byte [rax + 1], -65
    jg .utf8_t_1
.utf8_t_adv2:
    add rax, 2
    sub rcx, 2
    jnz .utf8_tail_step
    jmp .utf8_done
.utf8_t_1:
    inc rax
    dec rcx
    jnz .utf8_tail_step
.utf8_done:
    mov rax, r8
    ret
END_FUNC str_count_codepoints

;; ============================================================================
;; str_set_length(rdi = PyStrObject*) -> rax = self (fill ob_length from bytes)
;; ============================================================================
DEF_FUNC_BARE str_set_length
    push rbx                        ; aligns rsp to 16 before call
    mov rbx, rdi
    mov rsi, [rbx + PyStrObject.ob_size]
    lea rdi, [rbx + PyStrObject.data]
    call str_count_codepoints
    mov [rbx + PyStrObject.ob_length], rax
    mov rax, rbx
    pop rbx
    ret
END_FUNC str_set_length


;; ============================================================================
;; str_cp_index_build(rdi = PyStrObject*) -> rax = uint64_t* tagged offset table
;;
;; Lazily build and atomically publish a checkpoint table storing the UTF-8
;; byte offset of every STR_CP_IDX_STRIDE-th (16th) code point.  Entry k holds
;; (tag << 62) | byte_offset_of(k * 16) for 0 <= k <= (ob_length >> 4), where
;; tag in {1, 2, 3} indicates every code point in chunk k has uniform byte
;; width 1, 2, or 3 (allowing O(1) indexing and byte->cp without walking),
;; and tag == 0 indicates mixed widths or 4-byte characters.
;; Lock-free: if two threads build concurrently, the loser frees its table and
;; returns the published winner.
;; ============================================================================
DEF_FUNC_LOCAL str_cp_index_build
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8                      ; 5 pushes + 8 = 48, 16-aligned
    mov rbx, rdi                    ; PyStrObject*
    mov rax, [rbx + PyStrObject.ob_length]
    shr rax, STR_CP_IDX_SHIFT
    inc rax                         ; nentries = (ob_length >> 4) + 1
    lea rdi, [rax * 8]
    call ap_malloc
    mov r12, rax                    ; table ptr

    lea rdi, [rbx + PyStrObject.data]
    mov r13, [rbx + PyStrObject.ob_size]
    xor r14d, r14d                  ; byte cursor
    xor r8d, r8d                    ; code point index
    xor r9d, r9d                    ; table write index
    mov r10, [rbx + PyStrObject.ob_length]
.scib_chunk:
    mov r11, r14                    ; chunk_start_byte
    xor r15d, r15d                  ; chunk_width: 0=unset, 1..3=uniform, 4=mixed/4B
    lea rax, [r8 + STR_CP_IDX_STRIDE]
    cmp rax, r10
    jbe .scib_chunk_lim_ok
    mov rax, r10                    ; clamp to ob_length
.scib_chunk_lim_ok:
.scib_inner:
    cmp r8, rax
    jae .scib_chunk_done
    cmp r14, r13
    jae .scib_chunk_done
    mov rcx, r14                    ; prev byte cursor (saved in [rsp])
    mov [rsp], rcx
    CP_ADVANCE rdi, r13, r14, rcx, rdx, rsi
    mov rcx, r14
    sub rcx, [rsp]                  ; width of this code point (1..4)
    test r15d, r15d
    jnz .scib_check_w
    mov r15d, ecx                   ; first char sets uniform width (4 stays 4)
    jmp .scib_w_ok
.scib_check_w:
    cmp r15d, ecx
    je .scib_w_ok
    mov r15d, 4                     ; mixed widths
.scib_w_ok:
    inc r8
    jmp .scib_inner

.scib_chunk_done:
    cmp r15d, 3
    ja .scib_store                  ; 4 (mixed/4B) -> tag 0
    shl r15, 62                     ; tag in bits 62..63 (0 if empty trailing chunk)
    or r11, r15
.scib_store:
    mov [r12 + r9*8], r11
    inc r9
    cmp r8, r10
    jb .scib_chunk
    ; If ob_length is a multiple of STR_CP_IDX_STRIDE, write the trailing
    ; sentinel entry (tag 0, offset = r14 = ob_size).
    mov rax, r10
    shr rax, STR_CP_IDX_SHIFT
    cmp r9, rax
    ja .scib_publish
    mov [r12 + r9*8], r14

.scib_publish:
%ifdef HELGRIND
    HG_HAPPENS_BEFORE r12
    lea rcx, [rbx + PyStrObject.ob_cp_index]
    HG_DISABLE_CHECKING rcx, 8
%endif
    xor eax, eax
    lock cmpxchg [rbx + PyStrObject.ob_cp_index], r12
    jz .scib_won
    ; Another thread published first; free our duplicate and return winner.
    mov r13, rax
    mov rdi, r12
    call ap_free
    mov rax, r13
    HG_HAPPENS_AFTER rax
    jmp .scib_ret
.scib_won:
    mov rax, r12
.scib_ret:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC str_cp_index_build

;; ============================================================================
;; str_byte_to_cp(rdi = PyStrObject*, rsi = byte offset) -> rax = code point index
;; The inverse of str_cp_offset, for the methods that search in bytes and have
;; to report a position in code points.
;; ============================================================================
DEF_FUNC str_byte_to_cp
    mov rax, [rdi + PyStrObject.ob_size]
    cmp rax, [rdi + PyStrObject.ob_length]
    je .ascii                       ; one byte per code point
    test rsi, rsi
    jle .ascii                      ; <= 0 (0 or -1 "not found"): pass through
    cmp rsi, rax
    jae .at_end

    push rbx
    push r12
    push r13
    push r14
    mov r12, rax                    ; ob_size
    lea rbx, [rdi + PyStrObject.data]
    mov r14, rsi                    ; target byte offset
    xor r13d, r13d                  ; byte cursor
    xor eax, eax                    ; code points seen

%ifdef HELGRIND
    lea rcx, [rdi + PyStrObject.ob_cp_index]
    HG_DISABLE_CHECKING rcx, 8
%endif
    mov r8, [rdi + PyStrObject.ob_cp_index]
    test r8, r8
    jnz .btc_bsearch
    cmp qword [rdi + PyStrObject.ob_length], STR_CP_IDX_MIN_LEN
    jb .walk
    cmp r14, STR_CP_IDX_STRIDE
    jb .walk
    push rdi
    sub rsp, 8
    call str_cp_index_build
    add rsp, 8
    pop rdi
    mov r8, rax
.btc_bsearch:
    HG_HAPPENS_AFTER r8
    ; Binary search r8[0..hi] for largest lo with (r8[lo] & OFFMASK) <= r14.
    mov r10, STR_CP_IDX_OFFMASK
    xor ecx, ecx                    ; lo = 0
    mov rdx, [rdi + PyStrObject.ob_length]
    shr rdx, STR_CP_IDX_SHIFT       ; hi = ob_length >> 4
.btc_bs_loop:
    cmp rcx, rdx
    jae .btc_bs_done
    lea r9, [rcx + rdx + 1]
    shr r9, 1                       ; mid = (lo + hi + 1) >> 1
    mov rsi, [r8 + r9*8]
    and rsi, r10
    cmp rsi, r14
    ja .btc_bs_hi
    mov rcx, r9
    jmp .btc_bs_loop
.btc_bs_hi:
    lea rdx, [r9 - 1]
    jmp .btc_bs_loop
.btc_bs_done:
    mov r9, [r8 + rcx*8]
    mov r13, r9
    and r13, r10                    ; base byte offset of chunk lo
    mov rax, rcx
    shl rax, STR_CP_IDX_SHIFT       ; cp index of chunk lo
    shr r9, 62                      ; uniform chunk width tag (0..3)
    jz .walk
    mov rdx, r14
    sub rdx, r13                    ; delta bytes within chunk
    cmp r9d, 1
    je .btc_u1
    cmp r9d, 2
    je .btc_u2
    ; Uniform 3-byte chunk: exact division by 3 for delta < 48
    imul rcx, rdx, 0xAAAB
    shr rcx, 17
    lea rsi, [rcx + rcx*2]
    cmp rsi, rdx
    jne .walk                       ; misaligned byte offset -> exact scalar walk
    add rax, rcx
    jmp .btc_ret
.btc_u2:
    test rdx, 1
    jnz .walk                       ; misaligned byte offset -> exact scalar walk
    shr rdx, 1
.btc_u1:
    add rax, rdx
    jmp .btc_ret

.walk:
    cmp r13, r14
    jge .btc_ret
    cmp r13, r12
    jge .btc_ret
    CP_ADVANCE rbx, r12, r13, rcx, rdx, rsi
    inc rax
    jmp .walk
.btc_ret:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.at_end:
    mov rax, [rdi + PyStrObject.ob_length]
    leave
    ret
.ascii:
    mov rax, rsi
    leave
    ret
END_FUNC str_byte_to_cp

;; ============================================================================
;; str_cp_at(rdi = PyStrObject*, rsi = code point index) -> rax = the code
;; point, or -1 when the index is out of range.
;;
;; str_cp_offset gives the byte offset; this decodes the UTF-8 sequence that
;; starts there.  builtin_ord had the only decoder in the tree and it insists
;; the character is the whole string.
;; ============================================================================
global str_cp_at
DEF_FUNC str_cp_at
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    cmp r12, [rbx + PyStrObject.ob_length]
    jae .sca_out_of_range
    test r12, r12
    js .sca_out_of_range

    mov rdi, rbx
    mov rsi, r12
    call str_cp_offset          ; rax = the byte offset
    lea rcx, [rbx + PyStrObject.data]
    add rcx, rax

    movzx eax, byte [rcx]
    test al, 0x80
    jz .sca_done                ; ASCII: the byte is the code point

    mov r8d, eax
    and r8d, 0xf8
    cmp r8d, 0xf0
    je .sca_four
    mov r8d, eax
    and r8d, 0xf0
    cmp r8d, 0xe0
    je .sca_three

    and eax, 0x1f
    shl eax, 6
    movzx edx, byte [rcx + 1]
    and edx, 0x3f
    or eax, edx
    jmp .sca_done
.sca_three:
    and eax, 0x0f
    shl eax, 12
    movzx edx, byte [rcx + 1]
    and edx, 0x3f
    shl edx, 6
    or eax, edx
    movzx edx, byte [rcx + 2]
    and edx, 0x3f
    or eax, edx
    jmp .sca_done
.sca_four:
    and eax, 0x07
    shl eax, 18
    movzx edx, byte [rcx + 1]
    and edx, 0x3f
    shl edx, 12
    or eax, edx
    movzx edx, byte [rcx + 2]
    and edx, 0x3f
    shl edx, 6
    or eax, edx
    movzx edx, byte [rcx + 3]
    and edx, 0x3f
    or eax, edx
.sca_done:
    pop r12
    pop rbx
    leave
    ret
.sca_out_of_range:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC str_cp_at

;; ============================================================================
;; str_cp_offset(rdi = PyStrObject*, rsi = code point index) -> rax = byte offset
;; The index is not bounds-checked; an index at or past the end gives ob_size.
;; ============================================================================
DEF_FUNC_BARE str_cp_offset
    mov rax, [rdi + PyStrObject.ob_size]
    cmp rax, [rdi + PyStrObject.ob_length]
    je .ascii                       ; one byte per code point
    test rsi, rsi
    jle .zero
    cmp rsi, [rdi + PyStrObject.ob_length]
    jae .at_end
%ifndef HELGRIND
    ; Leaf O(1) fast path when the tagged checkpoint table is built and this
    ; chunk has uniform byte width (1, 2, or 3).
    mov r8, [rdi + PyStrObject.ob_cp_index]
    test r8, r8
    jz str_cp_offset_slow
    mov rcx, rsi
    shr rcx, STR_CP_IDX_SHIFT
    mov rax, [r8 + rcx*8]
    mov rdx, rax
    shr rdx, 62
    jz str_cp_offset_slow
    mov rcx, STR_CP_IDX_OFFMASK
    and rax, rcx                    ; base byte offset
    and esi, STR_CP_IDX_STRIDE - 1  ; rem within chunk (0..15)
    imul rsi, rdx                   ; rem * uniform_width
    add rax, rsi
    ret
%else
    jmp str_cp_offset_slow
%endif
.zero:
    xor eax, eax
    ret
.at_end:
    ret
.ascii:
    cmp rsi, rax
    cmovle rax, rsi
    ret
END_FUNC str_cp_offset

;; ============================================================================
;; str_cp_offset_slow(rdi = PyStrObject*, rsi = code point index) -> rax = byte offset
;; Cold path for str_cp_offset: lazily builds ob_cp_index and walks mixed chunks.
;; ============================================================================
DEF_FUNC_LOCAL str_cp_offset_slow
    push rbx
    push r12
    push r13
    push r14
    mov r12, [rdi + PyStrObject.ob_size]
    lea rbx, [rdi + PyStrObject.data]
    mov r14, rsi                    ; target code point index
    xor r13d, r13d                  ; byte cursor
    xor eax, eax                    ; code points seen

%ifdef HELGRIND
    lea rcx, [rdi + PyStrObject.ob_cp_index]
    HG_DISABLE_CHECKING rcx, 8
%endif
    mov r8, [rdi + PyStrObject.ob_cp_index]
    test r8, r8
    jnz .cpo_indexed
    cmp qword [rdi + PyStrObject.ob_length], STR_CP_IDX_MIN_LEN
    jb .walk
    cmp r14, STR_CP_IDX_STRIDE
    jb .walk
    push rdi
    sub rsp, 8
    call str_cp_index_build
    add rsp, 8
    pop rdi
    mov r8, rax
.cpo_indexed:
    HG_HAPPENS_AFTER r8
    mov rcx, r14
    shr rcx, STR_CP_IDX_SHIFT       ; chunk = target_cp >> 4
    mov r9, [r8 + rcx*8]
    mov rdx, r9
    shr rdx, 62
    mov r10, STR_CP_IDX_OFFMASK
    and r9, r10                     ; base byte offset at chunk * 16
    test edx, edx
    jz .cpo_mixed
    mov rax, r14
    and eax, STR_CP_IDX_STRIDE - 1
    imul rax, rdx
    add rax, r9
    jmp .cpo_done
.cpo_mixed:
    mov r13, r9
    mov rax, rcx
    shl rax, STR_CP_IDX_SHIFT       ; starting cp = chunk * 16

.walk:
    cmp rax, r14
    jge .cpo_ret
    cmp r13, r12
    jge .cpo_ret
    CP_ADVANCE rbx, r12, r13, rcx, rdx, rsi
    inc rax
    jmp .walk
.cpo_ret:
    mov rax, r13
.cpo_done:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC str_cp_offset_slow

;; ============================================================================
;; str_search_window(rdi = self, rsi = args, rdx = nargs, rcx = out[3])
;;   [out +  0] = pointer to the first byte of the window
;;   [out +  8] = window length in bytes
;;   [out + 16] = the window's start as a byte offset into self
;;   -> eax = 1 when the window is usable, 0 when nothing can match in it
;; Fails: -1
;;
;; Resolves the optional start/end window arguments shared by find, rfind,
;; index, rindex, and count.
;;
;; They are *code point* indices and clamp like a slice: negative counts from
;; the end, end is capped at the length, and a start past the end matches
;; nothing at all.  The search itself runs over bytes, so both are converted
;; through str_cp_offset; for ASCII, which is the common case, that is the
;; identity and costs one compare.
;; ============================================================================
SSW_SELF  equ 8
SSW_ARGS  equ 16
SSW_NARGS equ 24
SSW_OUT   equ 32
SSW_START equ 40
SSW_END   equ 48
SSW_FRAME equ 48            ; + 0 pushes = 48
DEF_FUNC str_search_window, SSW_FRAME
    mov [rbp - SSW_SELF], rdi
    mov [rbp - SSW_ARGS], rsi
    mov [rbp - SSW_NARGS], rdx
    mov [rbp - SSW_OUT], rcx

    ; Defaults: the whole string.
    xor eax, eax
    mov [rbp - SSW_START], rax
    mov rax, [rdi + PyStrObject.ob_length]
    mov [rbp - SSW_END], rax

    cmp qword [rbp - SSW_NARGS], 3
    jl .ssw_bounds_done

    mov rdi, [rbp - SSW_ARGS]
    mov rdi, [rdi + ARG2]             ; args[2] = start
    IS_NONE rdi
    je .ssw_start_done              ; None means the default, as in CPython
    extern obj_as_index_clamped
    call obj_as_index_clamped
    ERR_M1 .ssw_fail
    mov rdi, [rbp - SSW_SELF]
    test rax, rax
    jns .ssw_start_set
    add rax, [rdi + PyStrObject.ob_length]
    jns .ssw_start_set
    xor eax, eax                    ; still negative: clamp to the start
.ssw_start_set:
    mov [rbp - SSW_START], rax
.ssw_start_done:

    cmp qword [rbp - SSW_NARGS], 4
    jl .ssw_bounds_done
    mov rdi, [rbp - SSW_ARGS]
    mov rdi, [rdi + ARG3]             ; args[3] = end
    IS_NONE rdi
    je .ssw_bounds_done
    call obj_as_index_clamped
    ERR_M1 .ssw_fail
    mov rdi, [rbp - SSW_SELF]
    test rax, rax
    jns .ssw_end_set
    add rax, [rdi + PyStrObject.ob_length]
    jns .ssw_end_set
    xor eax, eax
.ssw_end_set:
    cmp rax, [rdi + PyStrObject.ob_length]
    jle .ssw_end_store
    mov rax, [rdi + PyStrObject.ob_length]
.ssw_end_store:
    mov [rbp - SSW_END], rax

.ssw_bounds_done:
    mov rdi, [rbp - SSW_SELF]
    mov rax, [rbp - SSW_START]
    cmp rax, [rdi + PyStrObject.ob_length]
    jg .ssw_nothing                 ; start past the end
    cmp rax, [rbp - SSW_END]
    jg .ssw_nothing                 ; start past end: an empty window matches nothing

    mov rsi, rax
    call str_cp_offset              ; start, in bytes
    mov [rbp - SSW_START], rax
    mov rdi, [rbp - SSW_SELF]
    mov rsi, [rbp - SSW_END]
    call str_cp_offset              ; end, in bytes
    mov rsi, [rbp - SSW_START]
    sub rax, rsi                    ; window length

    mov rcx, [rbp - SSW_OUT]
    mov rdi, [rbp - SSW_SELF]
    lea rdx, [rdi + PyStrObject.data]
    add rdx, rsi
    mov [rcx], rdx
    mov [rcx + 8], rax
    mov [rcx + 16], rsi
    mov eax, 1
    leave
    ret

.ssw_nothing:
    xor eax, eax
    leave
    ret
.ssw_fail:
    mov rax, -1                     ; a bound that is not an index
    leave
    ret
END_FUNC str_search_window



;; ============================================================================
;; codec_error_id(rdi = the errors= argument, a Value, or 0) -> eax
;;   0 = strict (the default), 1 = ignore, 2 = replace, -1 = anything else
;;
;; The three handlers the interpreter implements itself.  CPython has a
;; registry; reaching it from here would mean calling into Python, and the
;; three below are what the interpreter's own decoding needs.
;; ============================================================================
CEI_BUF   equ 32
CEI_FRAME equ 48            ; + 0 pushes = 48

DEF_FUNC codec_error_id, CEI_FRAME
    mov qword [rbp - CEI_BUF], 0
    mov qword [rbp - CEI_BUF + 8], 0
    mov qword [rbp - CEI_BUF + 16], 0
    mov qword [rbp - CEI_BUF + 24], 0
    test rdi, rdi
    jz .cei_strict
    LOAD_NONE rax
    cmp rdi, rax
    je .cei_strict
    V_TEST_PTR rdi, rax
    ja .cei_unknown
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .cei_is_str
    ; A subclass has str's layout and str's data, and bytes_check_errors_type
    ; -- which validates this same argument one call earlier -- already
    ; accepts one.  Refusing it here made the two disagree:
    ; b"...".decode("utf-8", MyStr("ignore")) got past the type check and then
    ; came back as "unknown error handler name 'ignore'".
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .cei_unknown
.cei_is_str:
    mov rcx, [rdi + PyStrObject.ob_size]
    cmp rcx, 24
    ja .cei_unknown
    lea rsi, [rbp - CEI_BUF]
    xor edx, edx
.cei_copy:
    cmp rdx, rcx
    jge .cei_done
    movzx eax, byte [rdi + PyStrObject.data + rdx]
    mov [rsi + rdx], al
    inc rdx
    jmp .cei_copy
.cei_done:
    lea rdi, [rbp - CEI_BUF]
    CSTRING rsi, "strict"
    call ap_strcmp
    test eax, eax
    jz .cei_strict
    lea rdi, [rbp - CEI_BUF]
    CSTRING rsi, "ignore"
    call ap_strcmp
    test eax, eax
    jz .cei_ignore
    lea rdi, [rbp - CEI_BUF]
    CSTRING rsi, "replace"
    call ap_strcmp
    test eax, eax
    jz .cei_replace
.cei_unknown:
    mov eax, -1
    leave
    ret
.cei_strict:
    xor eax, eax
    leave
    ret
.cei_ignore:
    mov eax, 1
    leave
    ret
.cei_replace:
    mov eax, 2
    leave
    ret
END_FUNC codec_error_id

;; ============================================================================
;; codec_via_python(rdi = the object, a Value; rsi = the encoding str or 0;
;;                  rdx = the errors argument, a Value, or 0;
;;                  ecx = 0 to encode, 1 to decode, 2 to encode a str the
;;                        UTF-8 fast path refused for holding a surrogate)
;;   -> rax = Value; 0 with an exception pending on failure
;;
;; Everything the interpreter cannot spell itself.  `_codecs` is Python -- it
;; holds the registry, the cache, CPython's normalizestring, the search
;; functions and the six error handlers -- and this is how a builtin method
;; reaches it: lazily import the module, pull `encode` or `decode` out of its
;; dict, cache the callable for the process's life, and call it.
;;
;; Direction 2 is the one that is not symmetric.  `_codecs.encode` of a utf-8
;; string ends in `str.encode`, which is what sends a surrogate-bearing string
;; here in the first place, so routing that case through it would recur
;; forever; it goes to `_codecs._encode_surrogates` instead, which takes the
;; same three arguments and so needs no second call shape.
;;
;; The pattern is builtin_open_fn's, down to parking kw_names_pending across
;; the import: an import runs whole module bodies, and the keyword names of
;; the call that got us here are not theirs.  The import cannot happen at
;; startup, which is the other half of why it is done here and not there.
;;
;; A codec written in Python can itself call str.encode, so this has to be
;; re-entrant; it is, because the only state it keeps is the three cached
;; callables and none is mutated after the first call.
;; ============================================================================
CVP_OBJ    equ 8
CVP_ENC    equ 16
CVP_ERR    equ 24
CVP_DIR    equ 32
CVP_ARGS   equ 56           ; three Values, the tp_call argument array
CVP_KW     equ 64           ; the parked kw_names_pending
CVP_TMP    equ 72           ; a name str being looked up
CVP_MOD    equ 80           ; the _codecs module
CVP_FRAME  equ 88            ; + 1 push = 96, 16-aligned
global codec_via_python
DEF_FUNC codec_via_python, CVP_FRAME
    push rbx
    mov [rbp - CVP_OBJ], rdi
    mov [rbp - CVP_ENC], rsi
    mov [rbp - CVP_ERR], rdx
    mov [rbp - CVP_DIR], rcx

    test ecx, ecx
    jz .cvp_encode
    cmp ecx, 2
    je .cvp_surrogates
    cmp ecx, 3
    je .cvp_dev_validate
    INTERP_GET rbx, codec_decode
    jmp .cvp_have_impl
.cvp_dev_validate:
    INTERP_GET rbx, codec_devval
    jmp .cvp_have_impl
.cvp_surrogates:
    INTERP_GET rbx, codec_surr
    jmp .cvp_have_impl
.cvp_encode:
    INTERP_GET rbx, codec_encode
.cvp_have_impl:
    test rbx, rbx
    jnz .cvp_call

    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - CVP_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0

    CSTRING rdi, "_codecs"
    call str_from_cstr_heap
    mov [rbp - CVP_TMP], rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    extern import_module
    call import_module          ; err: its 0 is tested below, once the name is released
    mov rbx, rax
    mov rdi, [rbp - CVP_TMP]
    call obj_decref
    test rbx, rbx
    jz .cvp_import_failed
    mov [rbp - CVP_MOD], rbx

    ; Both callables come out at once: the module is imported either way, and
    ; caching only the one asked for means importing again for the other.
    CSTRING rdi, "_encode_text"
    call str_from_cstr_heap
    mov [rbp - CVP_TMP], rax
    mov rbx, [rbp - CVP_MOD]
    mov rdi, [rbx + PyModuleObject.mod_dict]
    mov rsi, rax
    call dict_get       ; err: tested at .cvp_missing, which keeps what is pending
    mov rbx, rax
    mov rdi, [rbp - CVP_TMP]
    call obj_decref
    test rbx, rbx
    jz .cvp_missing
    mov rcx, [gs:ThreadState.interp]
    xchg rbx, [rcx + InterpState.codec_encode]
    XDECREF_V rbx, rdx

    CSTRING rdi, "_decode_text"
    call str_from_cstr_heap
    mov [rbp - CVP_TMP], rax
    mov rbx, [rbp - CVP_MOD]
    mov rdi, [rbx + PyModuleObject.mod_dict]
    mov rsi, rax
    call dict_get       ; err: tested at .cvp_missing, which keeps what is pending
    mov rbx, rax
    mov rdi, [rbp - CVP_TMP]
    call obj_decref
    test rbx, rbx
    jz .cvp_missing
    mov rcx, [gs:ThreadState.interp]
    xchg rbx, [rcx + InterpState.codec_decode]
    XDECREF_V rbx, rdx

    CSTRING rdi, "_encode_surrogates"
    call str_from_cstr_heap
    mov [rbp - CVP_TMP], rax
    mov rbx, [rbp - CVP_MOD]
    mov rdi, [rbx + PyModuleObject.mod_dict]
    mov rsi, rax
    call dict_get       ; err: tested at .cvp_missing, which keeps what is pending
    mov rbx, rax
    mov rdi, [rbp - CVP_TMP]
    call obj_decref
    test rbx, rbx
    jz .cvp_missing
    mov rcx, [gs:ThreadState.interp]
    xchg rbx, [rcx + InterpState.codec_surr]
    XDECREF_V rbx, rdx

    CSTRING rdi, "_dev_validate"
    call str_from_cstr_heap
    mov [rbp - CVP_TMP], rax
    mov rbx, [rbp - CVP_MOD]
    mov rdi, [rbx + PyModuleObject.mod_dict]
    mov rsi, rax
    call dict_get       ; err: tested at .cvp_missing, which keeps what is pending
    mov rbx, rax
    mov rdi, [rbp - CVP_TMP]
    call obj_decref
    test rbx, rbx
    jz .cvp_missing
    mov rcx, [gs:ThreadState.interp]
    xchg rbx, [rcx + InterpState.codec_devval]
    XDECREF_V rbx, rdx

    mov rax, [rbp - CVP_KW]
    mov [gs:ThreadState.kw_names_pending], rax

    mov rax, [rbp - CVP_DIR]
    test eax, eax
    jz .cvp_pick_encode
    cmp eax, 2
    je .cvp_pick_surrogates
    cmp eax, 3
    je .cvp_pick_dev_validate
    INTERP_GET rbx, codec_decode
    jmp .cvp_call
.cvp_pick_dev_validate:
    INTERP_GET rbx, codec_devval
    jmp .cvp_call
.cvp_pick_surrogates:
    INTERP_GET rbx, codec_surr
    jmp .cvp_call
.cvp_pick_encode:
    INTERP_GET rbx, codec_encode

.cvp_call:
    ; args = (obj, encoding, errors).  The two defaults are the ones CPython
    ; gives the same call, and they are built here rather than kept as
    ; constants because a str is a heap object.
    mov rax, [rbp - CVP_OBJ]
    mov [rbp - CVP_ARGS], rax

    mov rax, [rbp - CVP_ENC]
    test rax, rax
    jnz .cvp_have_enc
    CSTRING rdi, "utf-8"
    call str_from_cstr_heap
    mov [rbp - CVP_ENC], rax    ; ours to release below
    mov [rbp - CVP_ARGS + 8], rax
    jmp .cvp_errors
.cvp_have_enc:
    mov [rbp - CVP_ARGS + 8], rax
    mov qword [rbp - CVP_ENC], 0    ; borrowed: nothing to release

.cvp_errors:
    mov rax, [rbp - CVP_ERR]
    test rax, rax
    jz .cvp_default_err
    LOAD_NONE rcx
    cmp rax, rcx
    je .cvp_default_err
    mov [rbp - CVP_ARGS + 16], rax
    mov qword [rbp - CVP_ERR], 0
    jmp .cvp_invoke
.cvp_default_err:
    CSTRING rdi, "strict"
    call str_from_cstr_heap
    mov [rbp - CVP_ERR], rax
    mov [rbp - CVP_ARGS + 16], rax

.cvp_invoke:
    mov rax, [rbx + PyObject.ob_type]
    mov rcx, [rax + PyTypeObject.tp_call]
    test rcx, rcx
    jz .cvp_missing_call
    mov rdi, rbx
    lea rsi, [rbp - CVP_ARGS]
    mov edx, 3
    call rcx

.cvp_release:
    push rax
    sub rsp, 8                  ; 16-byte align
    mov rdi, [rbp - CVP_ENC]
    test rdi, rdi
    jz .cvp_no_enc_ref
    call obj_decref
.cvp_no_enc_ref:
    mov rdi, [rbp - CVP_ERR]
    test rdi, rdi
    jz .cvp_no_err_ref
    call obj_decref
.cvp_no_err_ref:
    add rsp, 8
    pop rax
    pop rbx
    leave
    ret

.cvp_missing_call:
    SET_EXC exc_TypeError_type, "_codecs.encode is not callable"
    xor eax, eax
    jmp .cvp_release

.cvp_missing:
.cvp_import_failed:
    ; import_module leaves its own exception pending; if it somehow did not,
    ; say what was being looked for.
    cmp qword [gs:ThreadState.current_exception], 0
    jne .cvp_failed_pending
    extern exc_LookupError_type
    SET_EXC exc_LookupError_type, "unknown encoding"
.cvp_failed_pending:
    xor eax, eax
    xor edx, edx
    mov qword [rbp - CVP_ENC], 0
    mov qword [rbp - CVP_ERR], 0
    pop rbx
    leave
    ret
END_FUNC codec_via_python

;; ============================================================================
;; codec_dev_validate(rdi = encoding Value or 0, rsi = errors Value or 0)
;;   -> rax = 0 ok, -1 with LookupError pending
;; In -X dev mode, eagerly validate encoding and error handler names even when
;; input is empty or encounters no encoding/decoding errors.
;; ============================================================================
CDV_ENC   equ 8
CDV_ERR   equ 16
CDV_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
global codec_dev_validate
DEF_FUNC codec_dev_validate, CDV_FRAME
    extern main_sysflags
    cmp byte [rel main_sysflags + SF_DEV_MODE], 0
    je .cdv_ok
    mov [rbp - CDV_ENC], rdi
    mov [rbp - CDV_ERR], rsi
    test rdi, rdi
    jz .cdv_chk_err
    call codec_id
    cmp eax, -1
    je .cdv_python
.cdv_chk_err:
    mov rdi, [rbp - CDV_ERR]
    test rdi, rdi
    jz .cdv_ok
    call codec_error_id
    cmp eax, -1
    jne .cdv_ok
.cdv_python:
    LOAD_NONE rdi
    mov rsi, [rbp - CDV_ENC]
    mov rdx, [rbp - CDV_ERR]
    mov ecx, 3
    call codec_via_python
    test rax, rax
    jz .cdv_fail
    DECREF_V rax, rcx
.cdv_ok:
    xor eax, eax
    leave
    ret
.cdv_fail:
    mov rax, -1
    leave
    ret
END_FUNC codec_dev_validate


;; ============================================================================
;; codec_id(rdi = encoding str, or 0 for the default) -> eax
;;   0 = utf-8, 1 = ascii, 2 = latin-1, -1 = something else
;;
;; The three codecs handled natively.  Anything else returns -1 so callers
;; fall through to codec_via_python (`_codecs.encode` / `_codecs.decode`),
;; which consults the codec registry, cache, and error handlers.
;; ============================================================================
CI_BUF   equ 48
CI_FRAME equ 264            ; + 1 push = 272, 16-aligned
DEF_FUNC codec_id, CI_FRAME
    push rbx
    ; ap_strcmp compares eight bytes at a time, so the buffer has to be zeroed
    ; past the terminator or it reads uninitialised stack.
    mov qword [rbp - CI_BUF], 0
    mov qword [rbp - CI_BUF + 8], 0
    mov qword [rbp - CI_BUF + 16], 0
    mov qword [rbp - CI_BUF + 24], 0
    mov qword [rbp - CI_BUF + 32], 0
    mov qword [rbp - CI_BUF + 40], 0
    test rdi, rdi
    jz .ci_utf8
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .ci_unknown
    mov rcx, [rdi + PyStrObject.ob_size]
    ; The EMPTY string is not utf-8, it is an unknown encoding: only the
    ; absence of an argument means the default.  `"a".encode("")` came back
    ; as b"a" where CPython raises LookupError.
    test rcx, rcx
    jz .ci_unknown
    cmp rcx, 31
    ja .ci_unknown

    ; Normalise: lowercase, and '_' for '-', as CPython's normalizestring does.
    lea rbx, [rbp - CI_BUF]
    xor edx, edx
.ci_norm:
    cmp rdx, rcx
    jge .ci_norm_done
    movzx eax, byte [rdi + PyStrObject.data + rdx]
    cmp al, '-'
    jne .ci_not_dash
    mov al, '_'
    jmp .ci_store
.ci_not_dash:
    cmp al, 'A'
    jb .ci_store
    cmp al, 'Z'
    ja .ci_store
    add al, 32
.ci_store:
    mov [rbx + rdx], al
    inc rdx
    jmp .ci_norm
.ci_norm_done:
    mov byte [rbx + rdx], 0

    mov rdi, rbx
    CSTRING rsi, "utf_8"
    call ap_strcmp
    test eax, eax
    jz .ci_utf8
    mov rdi, rbx
    CSTRING rsi, "utf8"
    call ap_strcmp
    test eax, eax
    jz .ci_utf8
    mov rdi, rbx
    CSTRING rsi, "ascii"
    call ap_strcmp
    test eax, eax
    jz .ci_ascii
    mov rdi, rbx
    CSTRING rsi, "us_ascii"
    call ap_strcmp
    test eax, eax
    jz .ci_ascii
    mov rdi, rbx
    CSTRING rsi, "latin_1"
    call ap_strcmp
    test eax, eax
    jz .ci_latin1
    mov rdi, rbx
    CSTRING rsi, "latin1"
    call ap_strcmp
    test eax, eax
    jz .ci_latin1
    mov rdi, rbx
    CSTRING rsi, "iso_8859_1"
    call ap_strcmp
    test eax, eax
    jz .ci_latin1
    mov rdi, rbx
    CSTRING rsi, "iso8859_1"
    call ap_strcmp
    test eax, eax
    jz .ci_latin1
    jmp .ci_unknown

.ci_utf8:
    xor eax, eax
    pop rbx
    leave
    ret
.ci_ascii:
    mov eax, 1
    pop rbx
    leave
    ret
.ci_latin1:
    mov eax, 2
    pop rbx
    leave
    ret
.ci_unknown:
    mov eax, -1
    pop rbx
    leave
    ret
END_FUNC codec_id

;; ============================================================================
;; str_from_cstr_heap(const char *cstr) -> rax = PyStrObject*
;; Always heap-allocates. For struct fields that need a real pointer.
;; ============================================================================
DEF_FUNC str_from_cstr_heap
    push rbx
    push r12

    mov rbx, rdi            ; save cstr

    ; Get string length
    call ap_strlen
    mov r12, rax             ; r12 = length

    ; Allocate: PyStrObject header + length + 8 (null + padding for 8-byte strcmp)
    lea rdi, [rax + PyStrObject.data + 8]
    call ap_malloc
    ; rax = new PyStrObject*

    ; Fill header
    INIT_OBJ_RC_S rax, rcx
    lea rcx, [rel str_type]
    mov [rax + PyObject.ob_type], rcx
    mov [rax + PyStrObject.ob_size], r12
    mov qword [rax + PyStrObject.ob_hash], -1  ; not computed
    mov qword [rax + PyStrObject.ob_cp_index], 0

    ; Copy string data
    mov rsi, rbx             ; source = cstr
    mov rbx, rax             ; rbx = obj ptr from here on
    lea rdi, [rax + PyStrObject.data]
    lea rdx, [r12 + 1]      ; length + null
    call ap_memcpy
    mov rax, rbx

    ; Zero-fill 8 bytes at NUL terminator for ap_strcmp 8-byte reads
    mov qword [rax + PyStrObject.data + r12], 0

    mov rdi, rax
    call str_set_length

    pop r12
    pop rbx
    leave
    ret
END_FUNC str_from_cstr_heap

;; ============================================================================
;; str_from_cstr(const char *cstr) -> rax = Value
;; Creates a string from a C string. Always returns heap heap ptr.
;; ============================================================================
DEF_FUNC_BARE str_from_cstr
    jmp str_from_cstr_heap
END_FUNC str_from_cstr

;; ============================================================================
;; str_alloc_bytes(int64_t nbytes, int64_t ncodepoints) -> rax = PyStrObject*
;;
;; An empty string of a known size, for a caller that is about to write the
;; bytes itself.  The header is complete and the NUL padding is in place; only
;; the data is uninitialised.
;;
;; This exists so that a method which already knows how long its result will be
;; does not have to build the result twice.  The shape it replaces was: scan to
;; size, `ap_malloc` a scratch buffer, fill it, hand it to `str_new_heap` --
;; which mallocs a SECOND time, copies the whole thing again, and rescans it
;; for code points a third time -- then free the scratch.  `join`, `replace`
;; and the case mappings all had it.
;;
;; BOTH lengths are the caller's to supply and they are not the same number.
;; `nbytes` is the byte count, `ncodepoints` what `len()` answers; they are
;; equal exactly when the result is ASCII, which is what every fast path in
;; the file tests for.  Pass 0 for `ncodepoints` and call `str_set_length`
;; afterwards when the count is not known until the bytes are written.
;; ============================================================================
DEF_FUNC str_alloc_bytes
    push rbx
    push r12
    mov rbx, rdi                ; nbytes
    mov r12, rsi                ; ncodepoints

    ; + 8 past the data so the word-at-a-time readers never run off the end.
    lea rdi, [rbx + PyStrObject.data + 8]
    call ap_malloc

    INIT_OBJ_RC_S rax, rcx
    lea rcx, [rel str_type]
    mov [rax + PyObject.ob_type], rcx
    mov [rax + PyStrObject.ob_size], rbx
    mov [rax + PyStrObject.ob_length], r12
    mov qword [rax + PyStrObject.ob_hash], -1
    mov qword [rax + PyStrObject.ob_cp_index], 0
    mov qword [rax + PyStrObject.data + rbx], 0

    pop r12
    pop rbx
    leave
    ret
END_FUNC str_alloc_bytes

;; ============================================================================
;; str_new_heap(const char *data, int64_t len) -> rax = PyStrObject*
;; Always heap-allocates. For struct fields and internal use.
;; ============================================================================
DEF_FUNC str_new_heap, 8            ; 3 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13

    mov rbx, rdi            ; save data ptr
    mov r12, rsi            ; save length

    ; Allocate: header + length + 8 (null + padding for 8-byte strcmp)
    lea rdi, [r12 + PyStrObject.data + 8]
    call ap_malloc
    mov r13, rax             ; r13 = new PyStrObject*

    ; Fill header
    INIT_OBJ_RC_S r13, rcx
    lea rcx, [rel str_type]
    mov [r13 + PyObject.ob_type], rcx
    mov [r13 + PyStrObject.ob_size], r12
    mov qword [r13 + PyStrObject.ob_hash], -1
    mov qword [r13 + PyStrObject.ob_cp_index], 0

    ; Copy data
    lea rdi, [r13 + PyStrObject.data]
    mov rsi, rbx
    mov rdx, r12
    call ap_memcpy

    ; Zero-fill 8 bytes at NUL position for ap_strcmp 8-byte reads
    mov qword [r13 + PyStrObject.data + r12], 0

    mov rdi, r13
    call str_set_length

    mov rax, r13
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC str_new_heap



;; ============================================================================
;; str_new_slice(rdi = the parent PyStrObject*, rsi = byte start,
;;               rdx = byte length) -> rax = PyStrObject*
;;
;; A run of a string's own bytes, as a new string.  Its point is the length:
;; when the PARENT is ASCII so is any slice of it, and the slice's code-point
;; count is its byte count -- which str_new_heap cannot know and rescans for.
;; str_count_codepoints' probe is cheap per byte and not free per call, and
;; over `s.strip()` on a 1000-byte string it was 17% of the work, rescanning
;; bytes the parent was established ASCII for when it was built.
;;
;; The caller has already decided WHICH bytes; nothing here is bounds-checked.
;; ============================================================================
SNS_START equ 8
SNS_OBJ   equ 16
SNS_ASCII equ 24
SNS_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
DEF_FUNC str_new_slice, SNS_FRAME
    cmp rdx, 2
    jbe .sns_piece
    push rbx
    push r12
    mov rbx, rdi                ; the parent
    mov r12, rdx                ; the length
    mov [rbp - SNS_START], rsi

    ; Is the parent ASCII?  Then so is any run of its bytes.
    xor ecx, ecx
    mov rax, [rbx + PyStrObject.ob_size]
    cmp rax, [rbx + PyStrObject.ob_length]
    sete cl
    mov [rbp - SNS_ASCII], rcx

    mov rdi, r12
    xor esi, esi                ; 0 means "count the code points afterwards"
    test ecx, ecx
    jz .sns_alloc
    mov rsi, r12                ; one code point per byte
.sns_alloc:
    call str_alloc_bytes
    mov [rbp - SNS_OBJ], rax

    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rbx + PyStrObject.data]
    add rsi, [rbp - SNS_START]
    mov rdx, r12
    call ap_memcpy

    mov rax, [rbp - SNS_OBJ]
    cmp qword [rbp - SNS_ASCII], 0
    jne .sns_done
    mov rdi, rax
    call str_set_length
    mov rax, [rbp - SNS_OBJ]
.sns_done:
    pop r12
    pop rbx
    leave
    ret
.sns_piece:
    lea rdi, [rdi + PyStrObject.data + rsi]
    mov rsi, rdx
    leave
    jmp str_new
END_FUNC str_new_slice

;; ============================================================================
;; str_char_table -- the 256 one-character latin-1 strings and the empty one,
;;   as real objects
;;
;; Pre-built singletons for all 256 latin-1 code points (matching CPython's
;; LATIN1(ch) cache) so `s[i]` and `for ch in s` return a static object
;; without allocating or recounting code points.  Entries above 127 hold
;; their two-byte UTF-8 encoding (ob_size = 2, ob_length = 1) and are
;; indexed by code point.
;;
;; Each entry is immortal (ob_ref_local = 0xFFFFFFFF, ob_ref_shared = 0,
;; ob_tid = 0), so ordinary INCREF/DECREF leaves it untouched and it is
;; permanently excluded from in-place string append.  `ob_hash` starts at -1
;; and caches the hash on first use.
;;
;; 64 bytes apiece (STR_CHAR_STRIDE): the 48-byte PyStrObject header plus
;; 16 bytes for the 1- or 2-byte UTF-8 payload, NUL terminator, and padding
;; for 8-byte alignment and word-at-a-time readers.
;; ============================================================================
STR_CHAR_STRIDE equ 64

section .data
global str_char_table
str_char_table:
%assign sci 0
%rep 128
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq str_type                 ; ob_type
    dq 1                        ; ob_size, in bytes
    dq -1                       ; ob_hash, not yet computed
    dq 1                        ; ob_length, in code points
    dq 0                        ; ob_cp_index
    db sci                      ; data: one ASCII byte
    times 7 db 0                ; the NUL, and the padding to the stride
%assign sci sci+1
%endrep
%rep 128
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq str_type                 ; ob_type
    dq 2                        ; ob_size: two bytes of UTF-8
    dq -1                       ; ob_hash, not yet computed
    dq 1                        ; ob_length: still one character
    dq 0                        ; ob_cp_index
    db 0xC0 | (sci >> 6)        ; data: the two-byte encoding of U+00xx
    db 0x80 | (sci & 0x3F)
    times 6 db 0
%assign sci sci+1
%endrep
; The entry after the last character: the empty string.
    dq 0x00000000FFFFFFFF
    dq 0
    dq str_type
    dq 0                        ; ob_size
    dq -1                       ; ob_hash, not yet computed
    dq 0                        ; ob_length
    dq 0                        ; ob_cp_index
    dq 0                        ; data: the NUL
section .text

;; ============================================================================
;; str_char(rdi = a code point 0..255) -> rax = the shared one-character str
;; The reference is owned, as every other string-returning function's is; on
;; an immortal object the increment simply never matters.
;; ============================================================================
DEF_FUNC_BARE str_char
    lea rax, [rel str_char_table]
    imul rdi, rdi, STR_CHAR_STRIDE
    add rax, rdi
    ret
END_FUNC str_char

;; ============================================================================
;; str_new(const char *data, int64_t len) -> rax = Value
;; Creates a string from data with given length.
;; ============================================================================
DEF_FUNC_BARE str_new
    ; One latin-1 character, and none, are objects that already exist.  They
    ; are what `s[i]`, `for ch in s` and `chr()` almost always ask for, and it
    ; is the difference between returning a pointer and doing a malloc, a copy
    ; and a code-point scan.
    cmp rsi, 2
    ja str_new_heap
    sub rsp, 8
    extern str_shared_char
    call str_shared_char
    add rsp, 8
    test rax, rax
    jz str_new_heap             ; a fragment, or a character outside the table
    ret
END_FUNC str_new

;; ============================================================================
;; str_cp_index_free(rdi = PyStrObject *self) -> void
;; Free and clear any lazily allocated UTF-8 code-point index. Preserves rdi/rsi.
;; ============================================================================
global str_cp_index_free
DEF_FUNC_BARE str_cp_index_free
    mov rax, [rdi + PyStrObject.ob_cp_index]
    test rax, rax
    jz .scif_done
    mov qword [rdi + PyStrObject.ob_cp_index], 0
    push rdi
    push rsi
    sub rsp, 8                      ; 2 pushes + sub 8 + retaddr = 16-aligned
    mov rdi, rax
    call ap_free
    add rsp, 8
    pop rsi
    pop rdi
.scif_done:
    ret
END_FUNC str_cp_index_free

;; ============================================================================
;; str_dealloc(rdi = PyObject *self) -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL str_dealloc
    mov rax, [rdi + PyStrObject.ob_cp_index]
    test rax, rax
    jz .sd_free
    push rdi                        ; aligns rsp to 16 before call
    mov rdi, rax
    call ap_free
    pop rdi
.sd_free:
    jmp ap_free
END_FUNC str_dealloc

;; ============================================================================
;; str_repr(PyObject *self) -> PyObject*
;; Returns string with surrounding single quotes: 'hello'
;; ============================================================================
DEF_FUNC str_repr                ; + 4 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi            ; rbx = self
    mov r12, [rbx + PyStrObject.ob_size]  ; r12 = src length

    ; Allocate worst case: header + 2 quotes + 4*length + 8 (NUL padding).
    ; Four, not two: a control character escapes to \xNN.
    lea rdi, [r12*4 + PyStrObject.data + 10]
    call ap_malloc
    mov r13, rax             ; r13 = new str

    ; Fill header
    INIT_OBJ_RC_S r13, rcx
    lea rcx, [rel str_type]
    mov [r13 + PyObject.ob_type], rcx
    mov qword [r13 + PyStrObject.ob_hash], -1
    mov qword [r13 + PyStrObject.ob_cp_index], 0

    ; Pick the delimiter as CPython does: a single quote normally, a double
    ; quote when the text contains ' and no ", so the quote inside needs no
    ; backslash.  This always used ' and escaped, so repr("a'b") came out as
    ; 'a\'b' where CPython gives "a'b".
    mov r14d, 0x27
    xor eax, eax                ; saw a single quote?
    xor ecx, ecx
.sr_scan:
    cmp rcx, r12
    jge .sr_scan_done
    movzx edx, byte [rbx + PyStrObject.data + rcx]
    cmp dl, 0x22                ; a double quote rules the switch out
    je .sr_scan_keep
    cmp dl, 0x27
    jne .sr_scan_next
    mov eax, 1
.sr_scan_next:
    inc rcx
    jmp .sr_scan
.sr_scan_done:
    test eax, eax
    jz .sr_scan_keep
    mov r14d, 0x22
.sr_scan_keep:

    ; Write opening quote
    mov [r13 + PyStrObject.data], r14b

    ; Copy with escaping: rsi=src, rdi=dst, rcx=src index
    lea rsi, [rbx + PyStrObject.data]
    lea rdi, [r13 + PyStrObject.data + 1]
    xor ecx, ecx

.sr_loop:
    cmp rcx, r12
    jge .sr_done
    movzx eax, byte [rsi + rcx]

    cmp al, 10               ; newline
    je .sr_esc_n
    cmp al, 13               ; carriage return
    je .sr_esc_r
    cmp al, 9                ; tab
    je .sr_esc_t
    cmp al, 0x5c             ; backslash
    je .sr_esc_bs
    cmp eax, r14d            ; the delimiter in use
    je .sr_esc_sq
    cmp al, 0x20             ; the other C0 controls have no letter escape
    jb .sr_esc_hex
    cmp al, 0x7f             ; and neither does DEL
    je .sr_esc_hex
    cmp al, 0x80
    jae .sr_wide

    ; Normal character
    mov [rdi], al
    inc rdi
    inc rcx
    jmp .sr_loop

.sr_wide:
    ; Above ASCII, repr escapes any non-printable code point (matching CPython:
    ; e.g. non-breaking space, soft hyphen, and combining marks are escaped,
    ; while printable accented letters pass through).
    push rcx
    push rsi
    push rdi
    push r12                    ; four, so the calls stay 16-byte aligned
    mov rdi, rsi
    mov rsi, rcx
    extern ucase_utf8_get
    call ucase_utf8_get         ; eax = codepoint, ecx = its width
    push rax
    push rcx
    mov edi, eax
    extern uflags_of
    call uflags_of              ; clobbers r8 and r9, hence the stack
    pop r9                      ; the width
    pop r8                      ; the codepoint
    mov r10d, eax
    pop r12
    pop rdi
    pop rsi
    pop rcx
    test r10d, 256              ; UF_PRINTABLE
    jz .sr_esc_wide

    ; Printable: its bytes go straight across.
    xor eax, eax
.sr_wide_copy:
    cmp eax, r9d
    jge .sr_loop
    mov r10b, [rsi + rcx]
    mov [rdi], r10b
    inc rdi
    inc rcx
    inc eax
    jmp .sr_wide_copy

.sr_esc_wide:
    ; \xNN below 256, \uXXXX below 65536, \UXXXXXXXX above.
    lea r11, [rel sr_hexdigits]
    mov byte [rdi], 0x5c
    cmp r8d, 0x100
    jae .sr_esc_u
    mov byte [rdi + 1], 'x'
    mov r10d, 2
    jmp .sr_esc_digits
.sr_esc_u:
    cmp r8d, 0x10000
    jae .sr_esc_bigu
    mov byte [rdi + 1], 'u'
    mov r10d, 4
    jmp .sr_esc_digits
.sr_esc_bigu:
    mov byte [rdi + 1], 'U'
    mov r10d, 8
.sr_esc_digits:
    add rdi, 2
    mov eax, r10d               ; nibbles left, high one first
.sr_esc_digit:
    test eax, eax
    jz .sr_esc_wide_done
    dec eax
    push rcx
    mov ecx, eax
    shl ecx, 2
    mov edx, r8d
    shr edx, cl
    pop rcx
    and edx, 0x0f
    movzx edx, byte [r11 + rdx]
    mov [rdi], dl
    inc rdi
    jmp .sr_esc_digit
.sr_esc_wide_done:
    movsxd r9, r9d
    add rcx, r9
    jmp .sr_loop

.sr_esc_n:
    mov byte [rdi], 0x5c     ; backslash
    mov byte [rdi + 1], 'n'
    add rdi, 2
    inc rcx
    jmp .sr_loop

.sr_esc_r:
    mov byte [rdi], 0x5c
    mov byte [rdi + 1], 'r'
    add rdi, 2
    inc rcx
    jmp .sr_loop

.sr_esc_t:
    mov byte [rdi], 0x5c
    mov byte [rdi + 1], 't'
    add rdi, 2
    inc rcx
    jmp .sr_loop

.sr_esc_bs:
    mov byte [rdi], 0x5c
    mov byte [rdi + 1], 0x5c
    add rdi, 2
    inc rcx
    jmp .sr_loop

.sr_esc_sq:
    mov byte [rdi], 0x5c
    mov [rdi + 1], r14b      ; the delimiter in use
    add rdi, 2
    inc rcx
    jmp .sr_loop

.sr_esc_hex:
    ; \xNN for control characters without a named escape (so repr("\x00")
    ; emits a readable, eval()-safe escape rather than a raw NUL).
    mov byte [rdi], 0x5c
    mov byte [rdi + 1], 'x'
    lea r8, [rel sr_hexdigits]
    mov edx, eax
    shr edx, 4
    and edx, 0x0f
    movzx edx, byte [r8 + rdx]
    mov [rdi + 2], dl
    mov edx, eax
    and edx, 0x0f
    movzx edx, byte [r8 + rdx]
    mov [rdi + 3], dl
    add rdi, 4
    inc rcx
    jmp .sr_loop

.sr_done:
    ; Write closing quote and null
    mov [rdi], r14b
    mov qword [rdi + 1], 0  ; 8-byte zero-fill for ap_strcmp

    ; Calculate actual ob_size: (rdi - data_start) + 1 for closing quote
    lea rax, [r13 + PyStrObject.data]
    sub rdi, rax               ; rdi = chars written including open quote
    inc rdi                    ; + closing quote
    mov [r13 + PyStrObject.ob_size], rdi

    mov rdi, r13
    call str_set_length
    mov rax, r13
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC str_repr

section .rodata
sr_hexdigits: db "0123456789abcdef"

section .text

;; ============================================================================
;; str_str(PyObject *self) -> rax = PyStrObject*
;;
;; tp_str: an exact str is handed straight back with an INCREF, and a
;; SUBCLASS is copied into an exact one.  That second half is CPython's
;; unicode_result_unchanged, and it is not decoration: `type(str(x))` is `str`
;; there for every x, and str was the ONE builtin here that answered its own
;; subclass -- bytes, int, float, tuple, list and dict all already normalise.
;;
;; What it cost was a crash, not a wrong repr.  A str subclass tells pickle
;; and copy how to rebuild itself with
;;
;;     def __getnewargs__(self): return (str(self), self.token_type)
;;
;; which is how every token class in CPython's email._header_value_parser is
;; written.  With str(self) answering the subclass, __getnewargs__ handed the
;; reconstructor an object of the very type it was reducing, copy.deepcopy
;; recursed for ever, and the native stack went before the recursion limit
;; could fire.
;;
;; This one function is the whole fix, because both spellings arrive here:
;; `str(x)` through builtin_str_fn -> obj_str -> tp_str, and `str.__str__(x)`
;; through DEF_DUNDER_STRREPR, which calls the DEFINING type's slot.
;; ============================================================================
DEF_FUNC_BARE str_str
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    jne str_str_copy
    INCREF rdi
    mov rax, rdi
    ret
END_FUNC str_str

;; ============================================================================
;; str_str_copy(PyStrObject *self) -> rax = an exact str
;;
;; The subclass arm of str_str, out of line because it is the rare one.  A str
;; subclass keeps its characters inline -- that is what TP_DICT_AT_TAIL is for
;; -- so ob_size and data read the same as on an exact str, and str_new_heap
;; stamps str_type on the copy by construction.
;; ============================================================================
DEF_FUNC_LOCAL str_str_copy
    mov rsi, [rdi + PyStrObject.ob_size]
    add rdi, PyStrObject.data
    call str_new_heap
    leave
    ret
END_FUNC str_str_copy

;; ============================================================================
;; SIP_ROUND - One SipHash compression round on (r8=v0, r9=v1, r10=v2, r11=v3)
;; ============================================================================
%macro SIP_ROUND 0
    add r8, r9
    add r10, r11
    rol r9, 13
    rol r11, 16
    xor r9, r8
    xor r11, r10
    rol r8, 32
    add r10, r9
    add r8, r11
    rol r9, 17
    rol r11, 21
    xor r9, r10
    xor r11, r8
    rol r10, 32
%endmacro

;; ============================================================================
;; bytes_hash_raw(rdi = const uint8_t *data, rsi = int64_t len) -> rax = hash
;; ABI: leaf
;; CPython 3.12 SipHash-1-3 over raw bytes using hash_secret (k0, k1).
;; Returns 0 for len == 0, and maps -1 to -2.
;; ============================================================================
DEF_FUNC_BARE bytes_hash_raw
    test rsi, rsi
    jz .bhr_empty

    mov rcx, rsi
    shl rcx, 56                     ; b = (uint64_t)len << 56

    mov rax, [rel hash_secret]      ; k0
    mov rdx, [rel hash_secret + 8]  ; k1
    mov r8,  0x736f6d6570736575
    xor r8, rax                     ; v0 = k0 ^ "somepseu"
    mov r9,  0x646f72616e646f6d
    xor r9, rdx                     ; v1 = k1 ^ "dorandom"
    mov r10, 0x6c7967656e657261
    xor r10, rax                    ; v2 = k0 ^ "lygenera"
    mov r11, 0x7465646279746573
    xor r11, rdx                    ; v3 = k1 ^ "tedbytes"

.bhr_loop8:
    cmp rsi, 8
    jb .bhr_tail
    mov rax, [rdi]
    add rdi, 8
    sub rsi, 8
    xor r11, rax
    SIP_ROUND
    xor r8, rax
    jmp .bhr_loop8

.bhr_tail:
    xor edx, edx
    cmp rsi, 4
    jb .bhr_lt4
    mov edx, [rdi]
    cmp rsi, 4
    je .bhr_fin
    movzx eax, byte [rdi + 4]
    shl rax, 32
    or rdx, rax
    cmp rsi, 5
    je .bhr_fin
    movzx eax, byte [rdi + 5]
    shl rax, 40
    or rdx, rax
    cmp rsi, 6
    je .bhr_fin
    movzx eax, byte [rdi + 6]
    shl rax, 48
    or rdx, rax
    jmp .bhr_fin

.bhr_lt4:
    cmp rsi, 2
    jb .bhr_lt2
    movzx edx, word [rdi]
    cmp rsi, 2
    je .bhr_fin
    movzx eax, byte [rdi + 2]
    shl eax, 16
    or edx, eax
    jmp .bhr_fin

.bhr_lt2:
    test rsi, rsi
    jz .bhr_fin
    movzx edx, byte [rdi]

.bhr_fin:
    or rcx, rdx
    xor r11, rcx
    SIP_ROUND
    xor r8, rcx
    xor r10, 0xff
    SIP_ROUND
    SIP_ROUND
    SIP_ROUND
    mov rax, r8
    xor rax, r9
    xor r10, r11
    xor rax, r10
    cmp rax, -1
    jne .bhr_out
    mov rax, -2
.bhr_out:
    ret
.bhr_empty:
    xor eax, eax
    ret
END_FUNC bytes_hash_raw

;; ============================================================================
;; str_hash_utf8_slow(rdi = const uint8_t *data, rsi = int64_t byte_len) -> rax
;; Hashes a non-ASCII UTF-8 string identically to CPython 3.12 by streaming its
;; compact UCS-1, UCS-2, or UCS-4 code-point representation into SipHash-1-3.
;; ============================================================================
DEF_FUNC_LOCAL str_hash_utf8_slow
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov r12, rdi                    ; r12 = data start
    lea r13, [rdi + rsi]            ; r13 = data end

    ; Pass 1: find compact UCS kind (1, 2, or 4) and code-point count
    mov edx, 1                      ; edx = kind
    xor ecx, ecx                    ; rcx = nchars
    mov rax, r12                    ; rax = cursor
.p1_loop:
    cmp rax, r13
    jae .p1_done
    movzx r8d, byte [rax]
    inc rcx
    test r8b, 0x80
    jz .p1_1
    cmp r8b, 0xe0
    jb .p1_2
    cmp r8b, 0xf0
    jb .p1_3
    mov edx, 4
    add rax, 4
    jmp .p1_loop
.p1_3:
    cmp edx, 2
    jae .p1_3a
    mov edx, 2
.p1_3a:
    add rax, 3
    jmp .p1_loop
.p1_2:
    cmp r8b, 0xc4
    jb .p1_2a
    cmp edx, 2
    jae .p1_2a
    mov edx, 2
.p1_2a:
    add rax, 2
    jmp .p1_loop
.p1_1:
    inc rax
    jmp .p1_loop

.p1_done:
    mov r14d, edx                   ; r14 = kind (1, 2, or 4)
    mov r15, rcx
    imul r15, r14                   ; r15 = total_bytes = nchars * kind
    shl r15, 56                     ; r15 = b = total_bytes << 56
    shl r14d, 3                     ; r14d = bits per code point (8, 16, or 32)

    ; Initialize SipHash-1-3 state
    mov rax, [rel hash_secret]
    mov rdx, [rel hash_secret + 8]
    mov r8,  0x736f6d6570736575
    xor r8, rax
    mov r9,  0x646f72616e646f6d
    xor r9, rdx
    mov r10, 0x6c7967656e657261
    xor r10, rax
    mov r11, 0x7465646279746573
    xor r11, rdx

    ; Pass 2: decode UTF-8 and pack little-endian code points into 64-bit words
    mov rsi, r12                    ; rsi = cursor
    xor ebx, ebx                    ; rbx = partial 64-bit word
    xor ecx, ecx                    ; ecx = bit offset (0..56)
.p2_loop:
    cmp rsi, r13
    jae .p2_fin
    movzx eax, byte [rsi]
    test al, 0x80
    jz .p2_1
    cmp al, 0xe0
    jb .p2_2
    cmp al, 0xf0
    jb .p2_3
    lea rdx, [rsi + 4]
    cmp rdx, r13
    ja .p2_1
    and eax, 0x07
    shl eax, 18
    movzx edx, byte [rsi + 1]
    and edx, 0x3f
    shl edx, 12
    or eax, edx
    movzx edx, byte [rsi + 2]
    and edx, 0x3f
    shl edx, 6
    or eax, edx
    movzx edx, byte [rsi + 3]
    and edx, 0x3f
    or eax, edx
    add rsi, 4
    jmp .p2_feed
.p2_3:
    lea rdx, [rsi + 3]
    cmp rdx, r13
    ja .p2_1
    and eax, 0x0f
    shl eax, 12
    movzx edx, byte [rsi + 1]
    and edx, 0x3f
    shl edx, 6
    or eax, edx
    movzx edx, byte [rsi + 2]
    and edx, 0x3f
    or eax, edx
    add rsi, 3
    jmp .p2_feed
.p2_2:
    lea rdx, [rsi + 2]
    cmp rdx, r13
    ja .p2_1
    and eax, 0x1f
    shl eax, 6
    movzx edx, byte [rsi + 1]
    and edx, 0x3f
    or eax, edx
    add rsi, 2
    jmp .p2_feed
.p2_1:
    inc rsi
.p2_feed:
    shl rax, cl
    or rbx, rax
    add ecx, r14d
    cmp ecx, 64
    jb .p2_loop
    xor r11, rbx
    SIP_ROUND
    xor r8, rbx
    xor ebx, ebx
    xor ecx, ecx
    jmp .p2_loop

.p2_fin:
    or r15, rbx
    xor r11, r15
    SIP_ROUND
    xor r8, r15
    xor r10, 0xff
    SIP_ROUND
    SIP_ROUND
    SIP_ROUND
    mov rax, r8
    xor rax, r9
    xor r10, r11
    xor rax, r10
    cmp rax, -1
    jne .p2_out
    mov rax, -2
.p2_out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC str_hash_utf8_slow

;; ============================================================================
;; str_hash(rdi = PyStrObject *self) -> rax = int64 hash
;; CPython 3.12 SipHash-1-3 with O(1) ASCII fast path and ob_hash caching.
;; ============================================================================
SH_SELF  equ 8
SH_FRAME equ 16                     ; + 0 pushes = 16, 16-aligned
DEF_FUNC str_hash, SH_FRAME
    mov rax, [rdi + PyStrObject.ob_hash]
    cmp rax, -1
    jne .done

    mov [rbp - SH_SELF], rdi
    mov rsi, [rdi + PyStrObject.ob_size]
    cmp rsi, [rdi + PyStrObject.ob_length]
    jne .non_ascii
    lea rdi, [rdi + PyStrObject.data]
    call bytes_hash_raw
    jmp .cache
.non_ascii:
    lea rdi, [rdi + PyStrObject.data]
    call str_hash_utf8_slow
.cache:
    mov rdi, [rbp - SH_SELF]
    mov [rdi + PyStrObject.ob_hash], rax
.done:
    leave
    ret
END_FUNC str_hash

;; ============================================================================
;; str_hash_bytes(rdi = const char *data, rsi = int64_t len) -> rax = the hash
;;
;; str_hash's body, given UTF-8 bytes rather than the object, so the intern
;; table agrees with str_hash on both ASCII and non-ASCII strings.
;; ============================================================================
DEF_FUNC_BARE str_hash_bytes
    test rsi, rsi
    jz .empty
    ; Fast ASCII check: 8 bytes at a time
    mov rdx, rdi
    mov rcx, rsi
    mov r8, 0x8080808080808080
.ascii8:
    cmp rcx, 8
    jb .ascii1
    test [rdx], r8
    jnz .non_ascii
    add rdx, 8
    sub rcx, 8
    jmp .ascii8
.ascii1:
    test rcx, rcx
    jz bytes_hash_raw
    test byte [rdx], 0x80
    jnz .non_ascii
    inc rdx
    dec rcx
    jmp .ascii1
.non_ascii:
    jmp str_hash_utf8_slow
.empty:
    xor eax, eax
    ret
END_FUNC str_hash_bytes

section .bss
alignb 8
global hash_secret
hash_secret: resb 24                ; k0 (8), k1 (8), suffix/hashsalt (8)
section .text

;; ============================================================================
;; str_concat(rdi = Value a, rsi = Value b) -> rax = PyStrObject* Value
;; Returns: owned
;; String concatenation via nb_add.
;; Fails: 0
;; ============================================================================
DEF_FUNC str_concat
    BINOP_REQUIRE_LEFT str_type, TYPE_FLAG_STR_SUBCLASS, 1
    ; Non-pointer Value cannot be a string
    V_TEST_PTR rsi, rcx
    ja .concat_type_error
    ; Verify right operand is a string (ob_type == str_type)
    mov rax, [rsi + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rdx, .concat_type_error

    push rbx
    push r12
    push r13
    push r14                ; 4 pushes, 16-aligned

    mov rbx, rdi            ; a
    mov r12, rsi            ; b

    ; Get lengths
    mov r13, [rbx + PyStrObject.ob_size]   ; len_a
    add r13, [r12 + PyStrObject.ob_size]   ; total length

    ; Allocate new string (+ 8 for NUL padding for 8-byte strcmp)
    lea rdi, [r13 + PyStrObject.data + 8]
    call mem_fits
    ERR_NULL .concat_out
    call ap_malloc
    mov r14, rax            ; save new str

    ; Fill header
    INIT_OBJ_RC_S rax, rcx
    lea rcx, [rel str_type]
    mov [rax + PyObject.ob_type], rcx
    mov [rax + PyStrObject.ob_size], r13
    mov qword [rax + PyStrObject.ob_hash], -1
    mov qword [rax + PyStrObject.ob_cp_index], 0
    ; Concatenating whole strings concatenates their code points too.
    mov rcx, [rbx + PyStrObject.ob_length]
    add rcx, [r12 + PyStrObject.ob_length]
    mov [rax + PyStrObject.ob_length], rcx

    ; Copy first string
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rbx + PyStrObject.data]
    mov rdx, [rbx + PyStrObject.ob_size]
    call ap_memcpy

    ; Copy second string
    mov rax, r14            ; reload new str
    mov rcx, [rbx + PyStrObject.ob_size]
    lea rdi, [rax + PyStrObject.data + rcx]
    lea rsi, [r12 + PyStrObject.data]
    mov rdx, [r12 + PyStrObject.ob_size]
    call ap_memcpy

    ; Zero-fill 8 bytes at NUL position for ap_strcmp
    mov rax, r14
    mov qword [rax + PyStrObject.data + r13], 0

.concat_out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.concat_type_error:
    CSTRING rdi, `can only concatenate str (not "\x01") to str`
    extern set_type_error_with_name
    call set_type_error_with_name
    leave
    ret
END_FUNC str_concat

;; ============================================================================
;; str_repeat(PyObject *str_obj, PyObject *int_obj) -> rax = Value
;; String repetition via nb_multiply
;; Fails: 0?
;; ============================================================================
SRE_RHS   equ 8             ; the count operand
SRE_OBJ   equ 16            ; the new str
SRE_I     equ 24            ; copy-loop counter
SRE_DST   equ 32            ; copy-loop destination
SRE_FRAME equ 32            ; + 4 pushes = 64, 16-aligned
DEF_FUNC str_repeat, SRE_FRAME
    BINOP_REQUIRE_LEFT str_type, TYPE_FLAG_STR_SUBCLASS, 1
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi            ; str
    ; A count too large for int64 truncates through __gmpz_get_si, so
    ; "a" * (2**64) quietly returned "".
    ; The count must be an index.  int_fits_i64 and int_to_i64 both read
    ; PyIntObject fields, so a str or a float count was dereferenced as one:
    ; "a" * "2" segfaulted and [1] * None reported an OverflowError.
    ; Not a count at all: DECLINE rather than raise, so the protocol carries
    ; on to the right operand's __rmul__.  This raised, and `x * R()` for an R
    ; with an __rmul__ never reached it.  op_binary_op words the failure when
    ; nothing else answers either.
    mov rdi, rsi
    mov [rbp - SRE_RHS], rsi
    extern binop_is_count
    call binop_is_count
    mov rsi, [rbp - SRE_RHS]
    test eax, eax
    jz .srep_decline
    extern seq_repeat_count
    call seq_repeat_count    ; __index__ counts, and one too big to be an
    ERR_M1 .srep_decline
    mov r12, rax             ; index is refused rather than truncated

    ; Clamp negative to 0
    test r12, r12
    jg .positive
    xor r12d, r12d
.positive:
    ; Exact str * 1 preserves identity, matching CPython.
    cmp r12, 1
    jne .srep_alloc
    IS_OBJ_TYPE rbx, str_type
    jne .srep_alloc
    mov rax, rbx
    INCREF rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.srep_alloc:

    mov r13, [rbx + PyStrObject.ob_size]   ; r13 = str length
    mov r14, r13
    imul r14, r12                           ; r14 = total length
    ; ("a"*16) * (2**60) wrapped to 0, allocated 40 bytes, and then ran the
    ; copy loop 2**60 times into it.
    jo .srep_overflow

    ; Allocate new string (+ 8 for NUL padding for 8-byte strcmp)
    lea rdi, [r14 + PyStrObject.data + 8]
    call mem_fits
    ERR_NULL .srep_decline
    call ap_malloc
    mov [rbp - SRE_OBJ], rax

    ; Fill header
    INIT_OBJ_RC_S rax, rcx
    lea rcx, [rel str_type]
    mov [rax + PyObject.ob_type], rcx
    mov [rax + PyStrObject.ob_size], r14
    mov qword [rax + PyStrObject.ob_hash], -1
    mov qword [rax + PyStrObject.ob_cp_index], 0
    mov rcx, [rbx + PyStrObject.ob_length]
    imul rcx, r12
    mov [rax + PyStrObject.ob_length], rcx

    ; Copy str r12 times
    lea rdi, [rax + PyStrObject.data]
    xor ecx, ecx            ; ecx = iteration counter
.repeat_loop:
    cmp rcx, r12
    jge .repeat_done
    mov [rbp - SRE_I], rcx
    mov [rbp - SRE_DST], rdi
    lea rsi, [rbx + PyStrObject.data]
    mov rdx, r13
    call ap_memcpy
    mov rdi, [rbp - SRE_DST]
    mov rcx, [rbp - SRE_I]
    add rdi, r13
    inc rcx
    jmp .repeat_loop

.repeat_done:
    ; Zero-fill 8 bytes at NUL position for ap_strcmp
    mov rax, [rbp - SRE_OBJ]
    mov qword [rax + PyStrObject.data + r14], 0

    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.srep_decline:
    xor eax, eax
    xor edx, edx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.srep_overflow:
    ; The limit is in characters, and the count there may still fit.
    imul r12, [rbx + PyStrObject.ob_length]
    jo .srep_too_long
    FAIL exc_MemoryError_type, "", .srep_decline
.srep_too_long:
    FAIL exc_OverflowError_type, "repeated string is too long", .srep_decline
END_FUNC str_repeat


;; ============================================================================
;; str_compare(left, right, op, left_tag, right_tag) -> (rax,edx) fat bool
;; Rich comparison for strings. Both operands are heap PyStrObject*.
;; Caller convention: rdi=left, rsi=right, edx=op, rcx=left_tag, r8=right_tag
;; Note: r8 may be unset by callers like max/min (rsi is always a valid heap
;; string in that case, so the TAG_RC_BIT guard is conservative-safe).
;; ============================================================================

DEF_FUNC str_compare
    push rbx
    push r12

    mov ebx, edx            ; save op

    ; --- Identity fast path: rdi is a str ptr Value, so only the same str matches ---
    cmp rdi, rsi
    je .identical

    ; Non-pointer Value cannot be a string
    V_TEST_PTR rsi, r8
    ja .not_string
    ; Heap pointer — verify ob_type == str_type
    mov rax, [rsi + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rdx, .not_string

    ; --- Compare over the byte lengths, NOT as C strings ---
    ; These are counted strings and embedded NUL is an ordinary byte, so
    ; compare with ap_memcmp over byte lengths rather than NUL-terminated
    ; ap_strcmp (so "a\0b" != "a\0c" and "a\0b" < "a\0c").
    ;
    ; Byte order is also the right ORDER: UTF-8 is constructed so that
    ; comparing encoded bytes lexicographically gives the same answer as
    ; comparing code points, so one ap_memcmp serves <, <=, > and >= over any
    ; string, ASCII or not.
    mov r12, [rdi + PyStrObject.ob_size]        ; left length, in bytes
    mov rdx, [rsi + PyStrObject.ob_size]        ; right length, in bytes
    lea rdi, [rdi + PyStrObject.data]
    lea rsi, [rsi + PyStrObject.data]

    cmp r12, rdx
    je .cmp_common                              ; equal lengths: compare it all
    ; Lengths differ.  Narrow rdx to the common prefix HERE, while the flags
    ; from that compare are still the ones that were set -- the op dispatch
    ; below is itself a compare and would overwrite them.
    cmovb rdx, r12                              ; rdx = min(left, right)

    ; For == and != a length mismatch IS the answer -- no data is read at all,
    ; which is the cheap exit a dict lookup or a keyword match takes.
    cmp ebx, PY_EQ
    je .ret_false
    cmp ebx, PY_NE
    je .ret_true
    ; Ordering: compare the common prefix, and only if that matches does the
    ; shorter string win by being a prefix of the longer.
    call ap_memcmp                              ; preserves rdx
    test eax, eax
    jnz .dispatch
    ; The prefix matched, so whichever ran out first is the smaller.  rdx is
    ; still the length compared, and it equals the left length exactly when
    ; the left string is the shorter one.
    mov eax, 1
    cmp r12, rdx
    jne .dispatch
    mov eax, -1
    jmp .dispatch

.cmp_common:
    call ap_memcmp

.dispatch:
    ; Dispatch on comparison op (ebx)
    cmp ebx, PY_NE
    je .do_ne
    cmp ebx, PY_EQ
    je .do_eq
    cmp ebx, PY_LT
    je .do_lt
    cmp ebx, PY_GT
    je .do_gt
    cmp ebx, PY_LE
    je .do_le
    ; fall through: PY_GE
    test eax, eax
    jge .ret_true
    jmp .ret_false
.do_lt:
    test eax, eax
    js .ret_true
    jmp .ret_false
.do_le:
    test eax, eax
    jle .ret_true
    jmp .ret_false
.do_eq:
    test eax, eax
    jz .ret_true
    jmp .ret_false
.do_ne:
    test eax, eax
    jnz .ret_true
    jmp .ret_false
.do_gt:
    test eax, eax
    jg .ret_true
    jmp .ret_false

.identical:
    ; The same object.  Zero is what ap_memcmp would have returned, so the
    ; ordinary dispatch below turns it into True for ==, <= and >= and False
    ; for the other three.
    xor eax, eax
    jmp .dispatch

.not_string:
    ; Right operand is not a string: DECLINE, for every op.
    ;
    ; Declining (NotImplemented) for EQ/NE as well lets the protocol try the
    ; other operand's __eq__/__ne__ before falling back to identity, and makes
    ; str.__eq__('a', 1) return NotImplemented as in CPython.
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.ret_true:
    RET_TRUE
    pop r12
    pop rbx
    leave
    ret
.ret_false:
    RET_FALSE
    pop r12
    pop rbx
    leave
    ret
END_FUNC str_compare

;; ============================================================================
;; str_len(PyObject *self) -> int64_t
;; sq_length: returns ob_size
;; ============================================================================
DEF_FUNC_BARE_LOCAL str_len
    ; Code points, which is what Python counts.  Equal to the byte length for
    ; anything ASCII, which is nearly everything.
    mov rax, [rdi + PyStrObject.ob_length]
    ret
END_FUNC str_len

;; ============================================================================
;; str_getitem(PyObject *self, int64_t index) -> rax = Value
;; sq_item: return single-char string at index
;; Fails: 0
;; ============================================================================
DEF_FUNC str_getitem, 8            ; 3 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13

    mov rbx, rdi            ; self
    mov r12, rsi            ; index, in code points

    ; Handle negative index
    test r12, r12
    jns .positive
    add r12, [rbx + PyStrObject.ob_length]
.positive:

    ; Bounds check
    cmp r12, [rbx + PyStrObject.ob_length]
    jge .index_error
    test r12, r12
    jl .index_error

    ; ASCII fast path: direct index into immortal str_char_table.
    mov rax, [rbx + PyStrObject.ob_size]
    cmp rax, [rbx + PyStrObject.ob_length]
    je .sg_ascii

    ; Single walk from cached cursor to find the code point's start offset,
    ; then derive its UTF-8 byte width from the leading byte.
    mov rdi, rbx
    mov rsi, r12
    call str_cp_offset
    mov r13, rax
    lea rdi, [rbx + PyStrObject.data]
    mov rsi, [rbx + PyStrObject.ob_size]
    mov rdx, r13
    call str_cp_width       ; the width of this one code point

    ; ASCII / Latin-1 single char goes through immortal str_char_table;
    ; wider BMP/astral code points allocate directly with known ob_length=1.
    cmp rax, 1
    je .sg_call_new
    cmp rax, 2
    jne .sg_alloc_one
    movzx ecx, byte [rbx + PyStrObject.data + r13]
    and ecx, 0xFE
    cmp ecx, 0xC2
    je .sg_call_new         ; U+0080..U+00FF lives in str_char_table
.sg_alloc_one:
    mov r12, rax            ; r12 = byte width (2, 3, or 4)
    mov rdi, rax
    mov esi, 1              ; known ob_length = 1 code point
    call str_alloc_bytes
    lea rcx, [rbx + PyStrObject.data + r13]
    cmp r12, 2
    jne .sg_copy_34
    movzx edx, word [rcx]
    mov [rax + PyStrObject.data], dx
    jmp .sg_done
.sg_copy_34:
    movzx edx, word [rcx]
    mov [rax + PyStrObject.data], dx
    mov dl, [rcx + 2]
    mov [rax + PyStrObject.data + 2], dl
    cmp r12, 4
    jne .sg_done
    mov dl, [rcx + 3]
    mov [rax + PyStrObject.data + 3], dl
    jmp .sg_done

.sg_call_new:
    lea rdi, [rbx + PyStrObject.data]
    add rdi, r13
    mov rsi, rax
    call str_new
    jmp .sg_done

.sg_ascii:
    movzx eax, byte [rbx + PyStrObject.data + r12]
    test al, 0x80
    jnz .sg_raw_byte
    shl eax, 6
    lea rcx, [rel str_char_table]
    add rax, rcx
    jmp .sg_done
.sg_raw_byte:
    lea rdi, [rbx + PyStrObject.data + r12]
    mov esi, 1
    call str_new_heap
.sg_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret

.index_error:
    SET_EXC exc_IndexError_type, "string index out of range"
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC str_getitem

;; ============================================================================
;; str_subscript(PyObject *self, PyObject *key) -> rax = Value
;; mp_subscript: index with int or slice key (for BINARY_SUBSCR)
;; Fails: 0
;; ============================================================================
DEF_FUNC str_subscript, 8
    push rbx

    mov rbx, rdi            ; save self

    ; Fast path: immediate int key
    V_IS_INT rsi, rdx
    jae .ss_smallint
    V_TEST_PTR rsi, rdx
    ja .ss_int
    mov rax, [rsi + PyObject.ob_type]
    lea rcx, [rel slice_type]
    cmp rax, rcx
    je .ss_slice

.ss_int:
    mov rdi, rsi
    lea rsi, [rel ss_index_msg] ; ...and the refusal names the key's type
    call obj_as_index_seq
    ERR_M1 .ss_fail
    mov rsi, rax
    jmp .ss_do_getitem
.ss_smallint:
    V_TO_I64 rsi
.ss_do_getitem:
    ; Call str_getitem — already returns a Value
    mov rdi, rbx
    call str_getitem            ; err: its 0 is this slot's own answer

    pop rbx
    leave
    ret

.ss_slice:
    mov rdi, rbx
    ; rsi = slice
    call str_getslice           ; err: its 0 is this slot's own answer
    pop rbx
    leave
    ret

.ss_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC str_subscript

section .rodata
ss_index_msg: db `string indices must be integers, not '\x01'`, 0
section .text

;; ============================================================================
;; str_contains(rdi=self, rsi=substr Value) -> int (0/1)
;; sq_contains: check if substr is in self using strstr
;; Fails: -1
;; ============================================================================
SC_ARG    equ 8             ; the operand as it arrived, for the refusal
SC_FRAME  equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC str_contains, SC_FRAME
    mov [rbp - SC_ARG], rsi

    ; Validate substr is a string (pointer with ob_type == str_type)
    V_TEST_PTR rsi, rdx
    ja .str_contains_type_error
    mov rax, [rsi + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, .str_contains_type_error

    ; Length-aware: ap_strstr stopped at the first NUL, so "b" in "a\x00b"
    ; was False.
    extern ap_memfind
    mov rcx, [rsi + PyStrObject.ob_size]
    lea rdx, [rsi + PyStrObject.data]
    mov rsi, [rdi + PyStrObject.ob_size]
    lea rdi, [rdi + PyStrObject.data]
    call ap_memfind
    test rax, rax
    setnz al
    movzx eax, al

    leave
    ret

.str_contains_type_error:
    mov rsi, [rbp - SC_ARG]
    CSTRING rdi, \
        `'in <string>' requires string as left operand, not \x01`
    call set_type_error_with_name
    mov rax, -1
    leave
    ret
END_FUNC str_contains

;; ============================================================================
;; str_bool(PyObject *self) -> int (0/1)
;; nb_bool: true if len > 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL str_bool
    cmp qword [rdi + PyStrObject.ob_size], 0
    setne al
    movzx eax, al
    ret
END_FUNC str_bool

;; ============================================================================
;; str_getslice(PyStrObject *str, PySliceObject *slice) -> PyStrObject*
;; Creates a new string from a slice of the original.
;; Fails: 0
;; ============================================================================
SGS_STR   equ 8
SGS_START equ 16
SGS_STEP  equ 24
SGS_LEN   equ 32
SGS_OUT   equ 40
SGS_POS   equ 48
SGS_I     equ 56
SGS_OFF   equ 64
SGS_FRAME equ 64            ; + 2 pushes = 80
DEF_FUNC_LOCAL str_getslice, SGS_FRAME
    push rbx
    push r12

    mov [rbp - SGS_STR], rdi
    mov rbx, rdi

    ; Slice indices are code-point indices, so the length handed to
    ; slice_indices is the code point count.  For an ASCII string that is the
    ; byte count and everything below reduces to the byte-wise version.
    mov rdi, rsi                ; the slice
    mov rsi, [rbx + PyStrObject.ob_length]
    call slice_indices
    ERR_M1 .sgs_fail
    mov [rbp - SGS_START], rax
    mov [rbp - SGS_STEP], rcx
    mov r12, rdx                ; stop

    ; slicelength
    test rcx, rcx
    jg .sgs_pos_step
    mov rax, [rbp - SGS_START]
    sub rax, r12
    jle .sgs_empty
    dec rax
    mov rcx, [rbp - SGS_STEP]
    neg rcx
    xor edx, edx
    div rcx
    inc rax
    jmp .sgs_have_len
.sgs_pos_step:
    mov rax, r12
    sub rax, [rbp - SGS_START]
    jle .sgs_empty
    mov rcx, [rbp - SGS_STEP]
    cmp rcx, 1
    je .sgs_have_len
    dec rax
    xor edx, edx
    div rcx
    inc rax
    jmp .sgs_have_len
.sgs_empty:
    xor eax, eax
.sgs_have_len:
    mov [rbp - SGS_LEN], rax

    ; A contiguous slice is a byte range, so it can be copied whole.
    cmp qword [rbp - SGS_STEP], 1
    jne .sgs_general
    mov rcx, [rbp - SGS_LEN]
    test rcx, rcx
    jz .sgs_step1_empty
    ; ASCII fast path: codepoint offsets == byte offsets, skip str_cp_offset.
    mov rax, [rbx + PyStrObject.ob_size]
    cmp rax, [rbx + PyStrObject.ob_length]
    je .sgs_step1_ascii
    mov rdi, rbx
    mov rsi, [rbp - SGS_START]
    call str_cp_offset
    mov r12, rax
    mov rdi, rbx
    mov rsi, [rbp - SGS_START]
    add rsi, [rbp - SGS_LEN]
    call str_cp_offset
    sub rax, r12
    cmp qword [rbp - SGS_LEN], 1
    je .sgs_step1_one
    ; Whole-string exact-str slice returns self without copying.
    cmp rax, [rbx + PyStrObject.ob_size]
    jne .sgs_step1_copy
    IS_OBJ_TYPE rbx, str_type
    jne .sgs_step1_copy
    INCREF rbx
    mov rax, rbx
    jmp .sgs_ret
.sgs_step1_copy:
    ; Code-point count is already known ([rbp - SGS_LEN]): allocate directly
    ; and memcpy without rescanning code points.
    mov [rbp - SGS_POS], rax        ; byte length
    cmp rax, 2
    jbe .sgs_step1_one              ; perhaps one that exists
    mov rdi, rax
    call mem_fits
    ERR_NULL .sgs_fail
    mov rsi, [rbp - SGS_LEN]
    call str_alloc_bytes
    mov [rbp - SGS_OUT], rax
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rbx + PyStrObject.data]
    add rsi, r12
    mov rdx, [rbp - SGS_POS]
    call ap_memcpy
    mov rax, [rbp - SGS_OUT]
    jmp .sgs_ret
.sgs_step1_ascii:
    mov r12, [rbp - SGS_START]
    mov rax, rcx                    ; byte length == codepoint length
    cmp rcx, 1
    je .sgs_step1_one
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rax
    call str_new_slice
    jmp .sgs_ret
.sgs_step1_one:
    lea rdi, [rbx + PyStrObject.data]
    add rdi, r12
    mov rsi, rax
    call str_new                ; str_new, so that s[i:i+1] is s[i]
    jmp .sgs_ret
.sgs_step1_empty:
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    call str_new_slice
    jmp .sgs_ret

.sgs_general:
    ; A strided slice copies whole code points, so the result's byte length is
    ; not known in advance; the source's is an upper bound.
    mov rdi, [rbx + PyStrObject.ob_size]
    add rdi, PyStrObject.data + 8
    call ap_malloc
    mov [rbp - SGS_OUT], rax
    INIT_OBJ_RC_S rax, rdx
    lea rdx, [rel str_type]
    mov [rax + PyObject.ob_type], rdx
    mov qword [rax + PyStrObject.ob_hash], -1
    mov qword [rax + PyStrObject.ob_cp_index], 0

    mov qword [rbp - SGS_POS], 0
    mov qword [rbp - SGS_I], 0
.sgs_copy:
    mov rax, [rbp - SGS_I]
    cmp rax, [rbp - SGS_LEN]
    jge .sgs_finish
    imul rax, [rbp - SGS_STEP]
    add rax, [rbp - SGS_START]   ; the source code point index
    mov r12, rax
    mov rdi, rbx
    mov rsi, r12
    call str_cp_offset
    mov [rbp - SGS_OFF], rax
    mov rdi, rbx
    lea rsi, [r12 + 1]
    call str_cp_offset
    mov rcx, [rbp - SGS_OFF]
    sub rax, rcx                 ; rax = width, rcx = byte offset
    push rax
.sgs_bytes:
    test rax, rax
    jz .sgs_bytes_done
    movzx edx, byte [rbx + PyStrObject.data + rcx]
    mov r8, [rbp - SGS_OUT]
    mov r9, [rbp - SGS_POS]
    mov [r8 + PyStrObject.data + r9], dl
    inc qword [rbp - SGS_POS]
    inc rcx
    dec rax
    jmp .sgs_bytes
.sgs_bytes_done:
    pop rax
    inc qword [rbp - SGS_I]
    jmp .sgs_copy

.sgs_finish:
    mov rax, [rbp - SGS_OUT]
    mov rcx, [rbp - SGS_POS]
    mov [rax + PyStrObject.ob_size], rcx
    mov qword [rax + PyStrObject.data + rcx], 0
    mov rcx, [rbp - SGS_LEN]
    mov [rax + PyStrObject.ob_length], rcx

.sgs_ret:
    pop r12
    pop rbx
    leave
    ret

.sgs_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC str_getslice

;; ============================================================================
;; String Iterator
;; ============================================================================

extern obj_decref
extern iter_self

;; str_tp_iter(PyStrObject *self) -> PyStrIterObject*
;; tp_iter for str type: create a new string iterator
;; ============================================================================
DEF_FUNC_LOCAL str_tp_iter, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx

    mov rbx, rdi               ; save str

    mov edi, PyStrIterObject_size
    call ap_malloc

    INIT_OBJ_RC_S rax, rcx
    ; Match CPython 3.12: ASCII strings (ob_size == ob_length) return
    ; str_ascii_iterator; non-ASCII strings return str_iterator.
    lea rcx, [rel str_ascii_iter_type]
    mov rdx, [rbx + PyStrObject.ob_size]
    cmp rdx, [rbx + PyStrObject.ob_length]
    je .sti_set_type
    lea rcx, [rel str_iter_type]
.sti_set_type:
    mov [rax + PyObject.ob_type], rcx
    mov [rax + PyStrIterObject.it_seq], rbx
    mov qword [rax + PyStrIterObject.it_index], 0

    ; INCREF the string
    INCREF rbx

    pop rbx
    leave
    ret
END_FUNC str_tp_iter

;; str_iter_next(PyStrIterObject *self) -> PyObject* or NULL
;; Return next character as a 1-char string, or NULL if exhausted
;; ============================================================================
SIN_IDX   equ 8             ; the byte index being read
SIN_FRAME equ 8             ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL str_iter_next, SIN_FRAME
    push rbx

    mov rbx, rdi                                      ; self (iter)
    mov rax, [rbx + PyStrIterObject.it_seq]            ; str
    test rax, rax
    jz .si_done                 ; already dropped, or cleared by the collector
    mov rcx, [rbx + PyStrIterObject.it_index]          ; index

    ; Check bounds (byte index vs ob_size)
    cmp rcx, [rax + PyStrObject.ob_size]
    jge .si_exhausted

    ; One whole code point, however many bytes that is: the index is a byte
    ; offset, and iterating a byte at a time cut multi-byte characters apart.
    ; str_cp_width, so this walk agrees with the ones len() and indexing use.
    mov [rbp - SIN_IDX], rcx
    mov rsi, [rax + PyStrObject.ob_size]
    lea rdi, [rax + PyStrObject.data]
    mov rdx, rcx
    call str_cp_width
    mov rcx, [rbp - SIN_IDX]
    add rax, rcx                    ; the byte offset just past this code point
    mov [rbx + PyStrIterObject.it_index], rax
    mov rdx, [rbx + PyStrIterObject.it_seq]
    lea rdi, [rdx + PyStrObject.data]
    add rdi, rcx
    mov rsi, rax
    sub rsi, rcx
    call str_new

    pop rbx
    leave
    ret

.si_exhausted:
    ; Drop the str at exhaustion, as CPython's striter does.  Clear before
    ; releasing -- list_iter_next carries the reason in full.  str_iter_dealloc
    ; still decrefs it_seq afterwards, which is fine: obj_decref is NULL-safe.
    mov rdi, [rbx + PyStrIterObject.it_seq]
    mov qword [rbx + PyStrIterObject.it_seq], 0
    call obj_decref
.si_done:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC str_iter_next

;; ============================================================================
;; str_ascii_iter_next(PyStrIterObject *self) -> PyObject* or NULL
;; Fast 1-byte ASCII character step (ob_size == ob_length).
;; ============================================================================
DEF_FUNC_LOCAL str_ascii_iter_next, 8       ; + 1 push = 16, 16-aligned
    push rbx

    mov rbx, rdi
    mov rax, [rbx + PyStrIterObject.it_seq]
    test rax, rax
    jz .sai_done
    mov rcx, [rbx + PyStrIterObject.it_index]
    cmp rcx, [rax + PyStrObject.ob_size]
    jge .sai_exhausted

    lea rdx, [rcx + 1]
    mov [rbx + PyStrIterObject.it_index], rdx
    lea rdi, [rax + PyStrObject.data + rcx]
    mov esi, 1
    call str_new

    pop rbx
    leave
    ret

.sai_exhausted:
    mov rdi, [rbx + PyStrIterObject.it_seq]
    mov qword [rbx + PyStrIterObject.it_seq], 0
    call obj_decref
.sai_done:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC str_ascii_iter_next

;; str_iter_dealloc(rdi = PyObject *self) -> void
;; ============================================================================
DEF_FUNC_LOCAL str_iter_dealloc, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    ; DECREF the string
    mov rdi, [rbx + PyStrIterObject.it_seq]
    call obj_decref

    ; Free self
    mov rdi, rbx
    call ap_free

    pop rbx
    leave
    ret
END_FUNC str_iter_dealloc

;; ============================================================================
;; Data section
;; ============================================================================
section .rodata

str_name: db "str", 0

section .data
; String number methods (for + and * operators)
align 8
str_number_methods:
    dq 0                    ; nb_add -- see list_number_methods; str_concat
                            ; is str_sequence_methods.sq_concat now
    dq 0                    ; nb_subtract     +8
    dq 0                    ; nb_multiply     +16 -- repetition is sq_repeat (CPython)
    dq str_mod              ; nb_remainder    +24
    dq 0                    ; nb_divmod       +32
    dq 0                    ; nb_power        +40
    dq 0                    ; nb_negative     +48
    dq 0                    ; nb_positive     +56
    dq 0                    ; nb_absolute     +64
    dq str_bool             ; nb_bool         +72
    dq 0                    ; nb_invert       +80
    dq 0                    ; nb_lshift       +88
    dq 0                    ; nb_rshift       +96
    dq 0                    ; nb_and          +104
    dq 0                    ; nb_xor          +112
    dq 0                    ; nb_or           +120
    dq 0                    ; nb_int          +128
    dq 0                    ; nb_float        +136
    dq 0                    ; nb_floor_divide +144
    dq 0                    ; nb_true_divide  +152
    dq 0                    ; nb_index        +160
    dq 0                        ; nb_iadd         +168
    dq 0                        ; nb_isub         +176
    dq 0                        ; nb_imul         +184
    dq 0                        ; nb_irem         +192
    dq 0                        ; nb_ipow         +200
    dq 0                        ; nb_ilshift      +208
    dq 0                        ; nb_irshift      +216
    dq 0                        ; nb_iand         +224
    dq 0                        ; nb_ixor         +232
    dq 0                        ; nb_ior          +240
    dq 0                        ; nb_ifloor_divide +248
    dq 0                        ; nb_itrue_divide +256
    dq 0 ; nb_matmul
    dq 0 ; nb_imatmul

; String sequence methods
align 8
str_sequence_methods:
    dq str_len              ; sq_length       +0
    ; str_concat lives here rather than in nb_add, so that `"a" + obj` asks
    ; obj's __radd__ before falling back to it -- PyNumber_Add tries both
    ; operands' nb_add and only then the left's sq_concat, and this one
    ; raises rather than declining, as CPython's does.
    dq str_concat           ; sq_concat       +8
    ; str_repeat is also nb_multiply, but it has to be here as well: the
    ; reflected form `3 * "ab"` reaches a sequence only through sq_repeat, and
    ; with this NULL the int's nb_multiply took the string and read its length.
    dq str_repeat           ; sq_repeat       +16
    dq str_getitem          ; sq_item         +24
    dq 0                    ; sq_ass_item     +32
    dq str_contains         ; sq_contains     +40
    dq 0                    ; sq_inplace_concat +48
    dq 0                    ; sq_inplace_repeat +56

; String mapping methods (for BINARY_SUBSCR with int key)
align 8
str_mapping_methods:
    dq str_len              ; mp_length       +0
    dq str_subscript         ; mp_subscript    +8
    dq 0                    ; mp_ass_subscript +16

; str type object
align 8
global str_type
str_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type        ; ob_type
    dq str_name         ; tp_name
    dq PyStrObject.data ; tp_basicsize (minimum, without data)
    dq str_dealloc      ; tp_dealloc
    dq str_repr         ; tp_repr
    dq str_str          ; tp_str (returns self for strings, no quotes)
    dq str_hash         ; tp_hash
    dq 0                ; tp_call
    dq 0                ; tp_getattr
    dq 0                ; tp_setattr
    dq str_compare      ; tp_richcompare
    dq str_tp_iter      ; tp_iter
    dq 0                ; tp_iternext
    dq 0                ; tp_init
    dq 0                ; tp_new
    dq str_number_methods    ; tp_as_number
    dq str_sequence_methods  ; tp_as_sequence
    dq str_mapping_methods   ; tp_as_mapping
    dq 0                ; tp_base
    dq 0                ; tp_dict
    dq 0                ; tp_mro
    dq TYPE_FLAG_STR_SUBCLASS ; tp_flags
    dq 0                ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; str_iter and str_ascii_iter type data
align 8
section .rodata
str_iter_name: db "str_iterator", 0
str_ascii_iter_name: db "str_ascii_iterator", 0

section .data
align 8
global str_iter_type
str_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq str_iter_name            ; tp_name
    dq PyStrIterObject_size     ; tp_basicsize
    dq str_iter_dealloc         ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq iter_self                ; tp_iter (return self)
    dq str_iter_next            ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq 0                        ; tp_flags
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

align 8
global str_ascii_iter_type
str_ascii_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq str_ascii_iter_name      ; tp_name
    dq PyStrIterObject_size     ; tp_basicsize
    dq str_iter_dealloc         ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq iter_self                ; tp_iter (return self)
    dq str_ascii_iter_next      ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq 0                        ; tp_flags
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set


section .data
align 8


