; sre.asm - SRE match engine for apython
; Direct u32 interpreter implementing CPython's regex bytecode
;
; Main entry: sre_match(SRE_State*, u32* pattern) -> 0/1
;             sre_search(SRE_State*) -> 0/1/-1
;
; Match engine registers (within sre_match):
;   rbx = u32 *pc (pattern code pointer)
;   r12 = SRE_State*
;   r13 = char index (position in string)
;   r14 = scratch / saved across calls
;   r15 = SRE_RepeatContext* chain head

%include "macros.inc"
%include "object.inc"
%include "sre.inc"

extern ap_malloc
extern ap_free
extern ap_realloc
extern ap_memcpy
extern obj_decref
extern obj_incref
extern exc_RuntimeError_type
extern sre_getchar
extern sre_category
extern sre_charset
extern sre_item_run
extern sre_span
extern sre_char_span
extern sre_at
extern sre_ascii_tolower
extern sre_unicode_tolower



;; ============================================================================
;; sre_state_init(SRE_State* state, SRE_PatternObject* pattern,
;;                PyStrObject* string, i64 pos, i64 endpos,
;;                SRE_CpCache* cache) -> rax = 0
;; Fails: -1
;; Initialize match state for a string.  It fails only when the subject is
;; refused, before anything is allocated: the state is all zeros then, which
;; sre_state_fini takes, so a caller may release it or not.
;;
;; cache may be NULL, and is for callers that init a state repeatedly over the
;; same subject -- the scanner behind finditer is the only one.  A non-ASCII
;; subject has to be decoded to u32 for random access, which is O(len); with a
;; cache that happens once and every later state borrows the result.  NULL
;; means decode and own, which is what every other caller wants.
;; ============================================================================
SSI_ENDPOS   equ 8       ; endpos (ASCII path); reused as state ptr (Unicode path)
SSI_BYTELEN  equ 16      ; byte length (Unicode path only)
SSI_UENDPOS  equ 24      ; endpos saved before clobber (Unicode path only)
SSI_CACHE    equ 32      ; SRE_CpCache*, or 0
SSI_S1    equ 56            ; spill slots, by nesting depth
SSI_S2    equ 64
SSI_FRAME equ 64            ; 48 + 16 slots, + 4 pushes = 96, 16-aligned

DEF_FUNC sre_state_init, SSI_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi               ; state
    mov r12, rsi               ; pattern
    mov r13, rdx               ; string
    mov r14, rcx               ; pos
    mov [rbp - SSI_ENDPOS], r8 ; save endpos
    mov [rbp - SSI_CACHE], r9  ; save the codepoint cache, or 0

    ; Zero out the state
    mov rdi, rbx
    xor eax, eax
    mov ecx, SRE_State_size / 8
.zero_loop:
    mov [rdi], rax
    add rdi, 8
    dec ecx
    jnz .zero_loop

    ; The subject has to BE a string before it is read as one.  The entry
    ; points in sre_pattern.asm check only their argument COUNT and hand
    ; args[0] straight through, so `p.match(5)` reached the dereference below
    ; with an int immediate and read PyStrObject.ob_size out of address 5.
    ; One call here covers every method that builds a state; finditer builds
    ; a scanner instead and calls it for itself.
    mov rdi, r13
    mov rsi, r12
    call sre_require_subject
    ERR_M1 .ssi_fail

    ; Set basic fields
    mov [rbx + SRE_State.pattern], r12
    mov [rbx + SRE_State.string_obj], r13

    ; Get the subject's data pointer and byte length (bytes via sre_subject_data,
    ; str via PyStrObject.data and PyStrObject.ob_size).
    mov rax, [r12 + SRE_PatternObject.is_bytes]
    mov [rbx + SRE_State.is_bytes], eax
    test rax, rax
    jz .ssi_str_data
    mov rdi, r13
    call bytes_like_ptr_len
    test ecx, ecx
    jnz .ssi_have_bytes_fast
    mov rdi, r13
    lea rsi, [rbx + SRE_State.buf_view]
    xor edx, edx                ; PyBUF_SIMPLE
    extern PyObject_GetBuffer
    call PyObject_GetBuffer     ; err: negative return checked below -> .ssi_fail
    test eax, eax
    js .ssi_fail
    mov rax, [rbx + SRE_State.buf_view + Py_buffer.buf]
    mov r10, [rbx + SRE_State.buf_view + Py_buffer.len]
.ssi_have_bytes_fast:
    mov [rbx + SRE_State.str_begin], rax
    lea rdx, [rax + r10]
    mov [rbx + SRE_State.str_end], rdx
    jmp .ssi_have_data
.ssi_str_data:
    lea rax, [r13 + PyStrObject.data]
    mov [rbx + SRE_State.str_begin], rax
    mov rcx, [r13 + PyStrObject.ob_size]
    lea rdx, [rax + rcx]
    mov [rbx + SRE_State.str_end], rdx
.ssi_have_data:

    ; Set flags from pattern
    mov eax, [r12 + SRE_PatternObject.flags]
    mov [rbx + SRE_State.flags], eax
    mov dword [rbx + SRE_State.match_all], 0
    mov dword [rbx + SRE_State.match_depth], 0

    ; Determine if ASCII or needs Unicode codepoint decode.
    ;
    ; A str is pure ASCII iff ob_size (bytes) == ob_length (code points),
    ; giving an O(1) check without scanning the subject on every match.
    ;
    ; A BYTES subject is byte-indexed by definition, so it takes the ASCII
    ; path whatever the values are: \xff in bytes is one element, not the
    ; start of a sequence.  It has no ob_length to consult, which is why the
    ; comparison sits behind the is_bytes test rather than beside it.
    mov dword [rbx + SRE_State.charsize], 1  ; assume ASCII
    mov qword [rbx + SRE_State.codepoint_buf], 0
    cmp dword [rbx + SRE_State.is_bytes], 0
    jne .ascii_done
    mov rax, [r13 + PyStrObject.ob_size]
    cmp rax, [r13 + PyStrObject.ob_length]
    jne .need_unicode          ; an empty str has both at 0 and lands here too

.ascii_done:
    ; Pure ASCII / bytes-like: str_begin/str_end are byte ptrs, charsize=1.
    ; Compute length from str_end - str_begin so buffer subjects (memoryview,
    ; array) do not read PyStrObject.ob_size from the wrong struct offset.
    mov rax, [rbx + SRE_State.str_end]
    sub rax, [rbx + SRE_State.str_begin]

    ; Clamp effective length with endpos
    mov rcx, [rbp - SSI_ENDPOS] ; endpos
    test rcx, rcx
    jl .ascii_endpos_done
    cmp rcx, rax
    jge .ascii_endpos_done
    mov rax, rcx               ; effective length = endpos
.ascii_endpos_done:
    mov [rbx + SRE_State.codepoint_len], rax
    ; Update str_end to reflect endpos
    mov rcx, [rbx + SRE_State.str_begin]
    add rcx, rax
    mov [rbx + SRE_State.str_end], rcx

    ; Clamp pos
    test r14, r14
    jge .pos_ok
    xor r14d, r14d
.pos_ok:
    cmp r14, rax
    jle .pos_ok2
    mov r14, rax
.pos_ok2:
    mov [rbx + SRE_State.str_pos], r14
    mov [rbx + SRE_State.str_start], r14
    mov [rbx + SRE_State.original_pos], r14

    jmp .init_marks

.need_unicode:
    mov dword [rbx + SRE_State.charsize], 4

    ; A cache already holding this subject's decode?  Borrow it: the scanner
    ; that owns the cache outlives every state built from it, and the subject
    ; is an immutable str, so the buffer can neither dangle nor go stale.
    ; r8 carries the codepoint count into the endpos clamp on both paths.
    mov rax, [rbp - SSI_CACHE]
    test rax, rax
    jz .nu_decode
    mov rdx, [rax + SRE_CpCache.buf]
    test rdx, rdx
    jz .nu_decode
    ; ...and of THIS subject.  A scanner's cache only ever sees one, but the
    ; module-level cache the pattern methods share sees a different string
    ; every other call.
    mov rcx, [rax + SRE_CpCache.subject]
    cmp rcx, r13
    jne .nu_evict
    mov [rbx + SRE_State.codepoint_buf], rdx
    mov [rbx + SRE_State.cpcache], rax      ; released by sre_state_fini
    inc qword [rax + SRE_CpCache.borrows]
    mov r8, [rax + SRE_CpCache.len]
    ; .utf8_clamp reads endpos from SSI_UENDPOS, which only the decode path
    ; below writes -- it moves endpos there because it needs SSI_ENDPOS for
    ; the state pointer.  Nothing has been clobbered on this path, so just
    ; put it where the clamp looks.
    mov rax, [rbp - SSI_ENDPOS]
    mov [rbp - SSI_UENDPOS], rax
    jmp .utf8_clamp            ; owns_cpbuf stays 0: the cache owns it

.nu_evict:
    ; A different subject.  Evicting is a FREE, and a scan that is still
    ; running holds a borrowed pointer into this buffer -- sub, subn, split
    ; and findall all run user code between matches, so a nested regex on
    ; another subject arrives here with the outer one live.  Freeing it there
    ; left the outer scan indexing released memory and answering from it.
    ;
    ; So: evict only when nothing is reading, and otherwise leave the cache
    ; alone and decode privately below, which is what the caller did before
    ; the cache existed.
    cmp qword [rax + SRE_CpCache.borrows], 0
    jne .nu_decode_private
    mov rdi, rdx
    mov [rbp - SSI_S1], rax
    call ap_free
    mov rax, [rbp - SSI_S1]
    mov qword [rax + SRE_CpCache.buf], 0
    mov rdi, [rax + SRE_CpCache.subject]
    mov qword [rax + SRE_CpCache.subject], 0
    mov [rbp - SSI_S1], rax
    call obj_decref
    mov rax, [rbp - SSI_S1]
    jmp .nu_decode

.nu_decode_private:
    ; Decode for this state alone, and do not hand it to the cache below.
    mov qword [rbp - SSI_CACHE], 0

.nu_decode:
    ; UTF-8 decode to u32 codepoint array
    mov rdi, [rbx + SRE_State.str_begin]
    mov rsi, [r13 + PyStrObject.ob_size]
    mov rax, [rbp - SSI_ENDPOS] ; save endpos before clobbering
    mov [rbp - SSI_UENDPOS], rax ; endpos in Unicode-path slot
    mov [rbp - SSI_ENDPOS], rbx  ; save state ptr (reuses slot)
    mov [rbp - SSI_BYTELEN], rsi ; save byte length

    ; Allocate codepoint buffer (worst case: byte_len codepoints)
    lea rdi, [rsi*4]           ; u32 per codepoint
    call ap_malloc
    mov rbx, [rbp - SSI_ENDPOS] ; restore state (slot reused)
    mov [rbx + SRE_State.codepoint_buf], rax

    ; Decode UTF-8
    mov rdi, [rbx + SRE_State.str_begin]
    mov rsi, [rbp - SSI_BYTELEN] ; byte length
    mov rdx, rax               ; output buffer
    xor ecx, ecx               ; byte index
    xor r8d, r8d               ; codepoint index

.utf8_decode:
    cmp rcx, rsi
    jge .utf8_done
    movzx eax, byte [rdi + rcx]
    cmp al, 0x80
    jb .utf8_1byte
    cmp al, 0xe0
    jb .utf8_2byte
    cmp al, 0xf0
    jb .utf8_3byte
    jmp .utf8_4byte

.utf8_1byte:
    mov [rdx + r8*4], eax
    inc rcx
    inc r8
    jmp .utf8_decode

.utf8_2byte:
    and eax, 0x1f
    shl eax, 6
    movzx r9d, byte [rdi + rcx + 1]
    and r9d, 0x3f
    or eax, r9d
    mov [rdx + r8*4], eax
    add rcx, 2
    inc r8
    jmp .utf8_decode

.utf8_3byte:
    and eax, 0x0f
    shl eax, 12
    movzx r9d, byte [rdi + rcx + 1]
    and r9d, 0x3f
    shl r9d, 6
    or eax, r9d
    movzx r9d, byte [rdi + rcx + 2]
    and r9d, 0x3f
    or eax, r9d
    mov [rdx + r8*4], eax
    add rcx, 3
    inc r8
    jmp .utf8_decode

.utf8_4byte:
    and eax, 0x07
    shl eax, 18
    movzx r9d, byte [rdi + rcx + 1]
    and r9d, 0x3f
    shl r9d, 12
    or eax, r9d
    movzx r9d, byte [rdi + rcx + 2]
    and r9d, 0x3f
    shl r9d, 6
    or eax, r9d
    movzx r9d, byte [rdi + rcx + 3]
    and r9d, 0x3f
    or eax, r9d
    mov [rdx + r8*4], eax
    add rcx, 4
    inc r8
    jmp .utf8_decode

.utf8_done:
    ; r8 is the full codepoint count, before any endpos clamp -- which is what
    ; the cache must hold, since endpos narrows a single match and the next
    ; one may not narrow at all.
    mov dword [rbx + SRE_State.owns_cpbuf], 1
    mov rax, [rbp - SSI_CACHE]
    test rax, rax
    jz .utf8_clamp
    mov rdx, [rbx + SRE_State.codepoint_buf]
    mov [rax + SRE_CpCache.buf], rdx
    mov [rax + SRE_CpCache.len], r8
    ; The subject is kept alive by the cache: its ADDRESS is the key, and a
    ; freed string whose address is reused would otherwise read as a hit.
    mov [rax + SRE_CpCache.subject], r13
    mov [rbp - SSI_S1], rax
    mov [rbp - SSI_S2], r8
    mov rdi, r13
    call obj_incref
    mov r8, [rbp - SSI_S2]
    mov rax, [rbp - SSI_S1]
    mov dword [rbx + SRE_State.owns_cpbuf], 0   ; the cache owns it now
    ; ...and this state is READING it, so it counts as a borrower like any
    ; other.  Only the borrow path registered, so the state that filled the
    ; cache was invisible to the eviction check -- and a nested scan on
    ; another subject freed the buffer the outer one was still indexing.
    mov [rbx + SRE_State.cpcache], rax
    inc qword [rax + SRE_CpCache.borrows]

.utf8_clamp:
    ; Clamp codepoint_len with endpos
    mov rcx, [rbp - SSI_UENDPOS] ; endpos (saved before clobber)
    test rcx, rcx
    jl .uni_endpos_done
    cmp rcx, r8
    jge .uni_endpos_done
    mov r8, rcx                ; effective length = endpos
.uni_endpos_done:
    mov [rbx + SRE_State.codepoint_len], r8

    ; Clamp pos for Unicode
    test r14, r14
    jge .upos_ok
    xor r14d, r14d
.upos_ok:
    cmp r14, r8
    jle .upos_ok2
    mov r14, r8
.upos_ok2:
    mov [rbx + SRE_State.str_pos], r14
    mov [rbx + SRE_State.str_start], r14
    mov [rbx + SRE_State.original_pos], r14

.init_marks:
    ; Allocate and initialize the marks array to -1: marks_size is a high-water
    ; mark, so unvisited group slots below it must read as -1 ("group did not
    ; match" -> span (-1, -1) and None).
    mov edi, SRE_MARKS_INITIAL * 8
    call ap_malloc
    mov [rbx + SRE_State.marks], rax
    mov qword [rbx + SRE_State.marks_count], SRE_MARKS_INITIAL
    mov qword [rbx + SRE_State.marks_size], SRE_MARKS_INITIAL  ; all uninitialised
    mov rdi, rbx
    call sre_state_reset_marks

    xor eax, eax
.ssi_out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.ssi_fail:
    mov rax, -1
    jmp .ssi_out
END_FUNC sre_state_init

;; ============================================================================
;; sre_require_subject(rdi = the subject Value, rsi = the pattern) -> rax = 0
;; Fails: -1
;;
;; A bytes-like subject is a different refusal from "that is not a string":
;; the pattern is a str pattern, and CPython says so.  Both are TypeError.
;; ============================================================================
global sre_require_subject
DEF_FUNC sre_require_subject
    ; rdi = the subject Value, rsi = the pattern object (0 = a str pattern)
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    extern str_type
extern bytes_new
    V_TEST_PTR rdi, rax
    ja .srs_not_string
    mov rax, [rdi + PyObject.ob_type]

    IS_TYPE rax, str_type
    je .srs_is_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .srs_is_str

    mov rdi, rbx
    extern bytes_like_ptr_len
    call bytes_like_ptr_len
    test ecx, ecx
    jnz .srs_is_bytes
    mov rdi, rbx
    extern PyObject_CheckBuffer
    call PyObject_CheckBuffer
    test eax, eax
    jnz .srs_is_bytes
    jmp .srs_not_string

.srs_is_str:
    test r12, r12
    jz .srs_ok
    cmp qword [r12 + SRE_PatternObject.is_bytes], 0
    jnz .srs_want_bytes
    jmp .srs_ok
.srs_is_bytes:
    test r12, r12
    jz .srs_want_str
    cmp qword [r12 + SRE_PatternObject.is_bytes], 0
    jz .srs_want_str

.srs_ok:
    xor eax, eax
.srs_out:
    pop r12
    pop rbx
    leave
    ret

.srs_want_str:
    extern exc_TypeError_type
    FAIL exc_TypeError_type, "cannot use a string pattern on a bytes-like object", .srs_fail
.srs_want_bytes:
    FAIL exc_TypeError_type, "cannot use a bytes pattern on a string-like object", .srs_fail

.srs_not_string:
    extern set_type_error_with_name
    mov rsi, rbx
    CSTRING rdi, `expected string or bytes-like object, got '\x01'`
    call set_type_error_with_name
.srs_fail:
    mov rax, -1
    jmp .srs_out
END_FUNC sre_require_subject

;; ============================================================================
;; sre_new_slice(rdi = the data, rsi = its length, edx = 1 for bytes)
;;   -> rax = a str or a bytes
;;
;; Centralizes str-vs-bytes slice creation for every engine result.
;; ============================================================================
global sre_new_slice
DEF_FUNC sre_new_slice
    test edx, edx
    jnz .sns_bytes
    extern str_new_heap
    call str_new_heap
    leave
    ret
.sns_bytes:
    push rdi
    push rsi
    mov rdi, rsi
    call bytes_new
    pop rdx                     ; length
    pop rsi                     ; source
    test rax, rax
    jz .sns_fail
    push rax
    sub rsp, 8
    lea rdi, [rax + PyBytesObject.data]
    call ap_memcpy
    add rsp, 8
    pop rax
    leave
    ret
.sns_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC sre_new_slice

;; ============================================================================
;; sre_concat(rdi = a Value, rsi = a Value, edx = 1 for bytes) -> a Value
;; Fails: 0
;;
;; str_concat for one kind and bytes concatenation for the other.  Both take
;; over neither reference: the caller owns what it passed in, as str_concat
;; has it.
;; ============================================================================
SCC_A     equ 8
SCC_B     equ 16
SCC_ADATA equ 24
SCC_ALEN  equ 32
SCC_BDATA equ 40
SCC_BLEN  equ 48
SCC_OUT   equ 56
SCC_FRAME equ 64            ; + 0 pushes = 64
global sre_concat
DEF_FUNC sre_concat, SCC_FRAME
    test edx, edx
    jnz .scc_bytes
    ; str_concat's message is the one `'a' + 5` gets; CPython reports this
    ; from the join that assembles the result, and names the item.
    mov [rbp - SCC_B], rsi
    V_TEST_PTR rsi, rax
    ja .scc_str_type_error
    mov rax, [rsi + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    jne .scc_str_type_error
    extern str_concat
    call str_concat           ; err: both were just checked to be exact strs
    leave
    ret
.scc_str_type_error:
    mov rsi, [rbp - SCC_B]
    lea rdi, [rel scc_notstr]
    call set_type_error_with_name
    jmp .scc_fail
.scc_bytes:
    ; Validate both operands (one may be a callable replacement's return value)
    ; and extract bytes-like storage via bytes_like_ptr_len so bytearray
    ; replacements work as in CPython.
    mov [rbp - SCC_A], rdi
    mov [rbp - SCC_B], rsi
    call bytes_like_ptr_len     ; rdi, the left
    test ecx, ecx
    jz .scc_type_error
    mov [rbp - SCC_ADATA], rax
    mov [rbp - SCC_ALEN], r10
    mov rdi, [rbp - SCC_B]
    call bytes_like_ptr_len
    test ecx, ecx
    jz .scc_type_error
    mov [rbp - SCC_BDATA], rax
    mov [rbp - SCC_BLEN], r10

    mov rdi, [rbp - SCC_ALEN]
    add rdi, [rbp - SCC_BLEN]
    call bytes_new
    test rax, rax
    jz .scc_fail
    mov [rbp - SCC_OUT], rax
    lea rdi, [rax + PyBytesObject.data]
    mov rsi, [rbp - SCC_ADATA]
    mov rdx, [rbp - SCC_ALEN]
    call ap_memcpy
    mov rax, [rbp - SCC_OUT]
    lea rdi, [rax + PyBytesObject.data]
    add rdi, [rbp - SCC_ALEN]
    mov rsi, [rbp - SCC_BDATA]
    mov rdx, [rbp - SCC_BLEN]
    call ap_memcpy
    mov rax, [rbp - SCC_OUT]
    leave
    ret
.scc_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
.scc_type_error:
    ; CPython reports this from the join that builds the result, naming the
    ; offending type: "sequence item 0: expected a bytes-like object, int
    ; found".  The item index is not knowable here; the rest is.
    mov rsi, [rbp - SCC_B]
    lea rdi, [rel scc_notbytes]
    call set_type_error_with_name
    jmp .scc_fail
END_FUNC sre_concat

section .rodata
scc_notbytes:
    db "sequence item 0: expected a bytes-like object, ", 1, " found", 0
scc_notstr:
    db "sequence item 0: expected str instance, ", 1, " found", 0
section .text

;; ============================================================================
;; sre_empty(edx = 1 for bytes) -> rax = "" or b""
;; The seed a join or a substitution starts from.
;; ============================================================================
global sre_empty
DEF_FUNC sre_empty
    test edx, edx
    jnz .se_bytes
    CSTRING rdi, ""
    extern str_from_cstr_heap
    call str_from_cstr_heap
    leave
    ret
.se_bytes:
    xor edi, edi
    call bytes_new
    leave
    ret
END_FUNC sre_empty

;; ============================================================================
;; sre_state_fini(rdi = SRE_State* state) -> nothing
;; Clean up match state.
;; ============================================================================
DEF_FUNC sre_state_fini, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    ; Free marks array
    mov rdi, [rbx + SRE_State.marks]
    test rdi, rdi
    jz .no_marks
    call ap_free
.no_marks:

    ; Let go of a cache this state was reading, so it may be evicted again.
    mov rax, [rbx + SRE_State.cpcache]
    test rax, rax
    jz .no_borrow
    mov qword [rbx + SRE_State.cpcache], 0
    dec qword [rax + SRE_CpCache.borrows]
.no_borrow:

    ; Free the codepoint buffer, unless it is borrowed from a cache that
    ; outlives this state.
    cmp dword [rbx + SRE_State.owns_cpbuf], 0
    je .no_cp
    mov rdi, [rbx + SRE_State.codepoint_buf]
    test rdi, rdi
    jz .no_cp
    call ap_free
.no_cp:

    cmp qword [rbx + SRE_State.buf_view + Py_buffer.obj], 0
    je .no_buf
    lea rdi, [rbx + SRE_State.buf_view]
    extern PyBuffer_Release
    call PyBuffer_Release
.no_buf:

    mov rdi, [rbx + SRE_State.stack_base]
    test rdi, rdi
    jz .no_stack
    call ap_free
    mov qword [rbx + SRE_State.stack_base], 0
.no_stack:

    pop rbx
    leave
    ret
END_FUNC sre_state_fini

;; ============================================================================
;; sre_stack_push(rdi = SRE_State*) -> rax = SRE_MatchFrame*
;; Push a 64-byte continuation frame onto the state's growable heap stack.
;; ============================================================================
DEF_FUNC_LOCAL sre_stack_push, 8        ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov ecx, [rbx + SRE_State.stack_sp]
    cmp ecx, [rbx + SRE_State.stack_cap]
    jb .ssp_fast
    mov eax, [rbx + SRE_State.stack_cap]
    test eax, eax
    jnz .ssp_double
    mov eax, 64
    jmp .ssp_grow
.ssp_double:
    shl rax, 1
.ssp_grow:
    push rax
    sub rsp, 8
    mov rdi, [rbx + SRE_State.stack_base]
    mov rsi, rax
    shl rsi, 6                  ; * SRE_MatchFrame_size (64)
    call ap_realloc
    add rsp, 8
    pop rdx                     ; new_cap
    mov [rbx + SRE_State.stack_base], rax
    mov [rbx + SRE_State.stack_cap], edx
    mov ecx, [rbx + SRE_State.stack_sp]
.ssp_fast:
    lea eax, [rcx + 1]
    mov [rbx + SRE_State.stack_sp], eax
    shl rcx, 6                  ; * 64
    mov rax, [rbx + SRE_State.stack_base]
    add rax, rcx
    pop rbx
    leave
    ret
END_FUNC sre_stack_push

;; ============================================================================
;; sre_state_reset_marks(rdi = SRE_State* state) -> nothing
;;
;; Every attempt at a new starting position begins here, and so does the
;; state's own construction.  Every slot at or above marks_size already reads
;; -1: a mark is written only by sre_state_set_mark, which raises marks_size
;; over it, or by sre_restore_marks, which clears what it lowers marks_size
;; past.  So only the slots below marks_size go back to -1.  Clearing the
;; whole array instead was a fifth of every re.search().
;; ============================================================================
global sre_state_reset_marks
DEF_FUNC_BARE sre_state_reset_marks
    mov rcx, [rdi + SRE_State.marks_size]
    mov qword [rdi + SRE_State.marks_size], 0
    mov qword [rdi + SRE_State.lastmark], -1
    mov qword [rdi + SRE_State.lastindex], -1
    mov qword [rdi + SRE_State.repeat_ctx], 0
    mov rax, [rdi + SRE_State.marks]
    test rax, rax
    jz .srm_done
.srm_loop:
    test rcx, rcx
    jz .srm_done
    dec rcx
    mov qword [rax + rcx*8], -1
    jmp .srm_loop
.srm_done:
    ret
END_FUNC sre_state_reset_marks

;; ============================================================================
;; sre_state_set_mark(rdi = SRE_State* state, rsi = i64 mark_id, rdx = i64 pos) -> nothing
;; Set a mark (group boundary) in the state.
;; ============================================================================
SRE_MAX_MARKS equ 4096
DEF_FUNC_LOCAL sre_state_set_mark, 8            ; 1 pushes, so rsp is 16-aligned
    ; rdi = state, rsi = mark_id, rdx = pos
    push rbx
    mov rbx, rdi

    ; A group index out of a crafted pattern is unbounded, and growing to
    ; twice it asks the allocator for whatever it says.  No compiled pattern
    ; has a thousand groups; CPython's own limit is 100 in a single pattern.
    cmp rsi, SRE_MAX_MARKS
    jae .mark_refuse

    ; Ensure marks array is large enough
    mov rcx, [rbx + SRE_State.marks_count]
    cmp rsi, rcx
    jb .mark_fits

    ; Grow marks array
    lea rdi, [rsi + 1]
    shl rdi, 1                 ; double requested size
    mov r8, [rbx + SRE_State.marks_count]   ; the old count, for the fill
    mov [rbx + SRE_State.marks_count], rdi
    shl rdi, 3                 ; * 8 bytes per mark
    push rsi
    push rdx
    push r8
    push r8                     ; a pair, so the call stays 16-byte aligned
    mov rsi, rdi               ; new size
    mov rdi, [rbx + SRE_State.marks]
    call ap_realloc
    pop r8
    pop r8
    pop rdx
    pop rsi
    mov [rbx + SRE_State.marks], rax
    ; The new tail is uninitialised, and it has to read as "never matched".
    mov rcx, [rbx + SRE_State.marks_count]
.mark_fill:
    cmp r8, rcx
    jge .mark_fits
    mov qword [rax + r8*8], -1
    inc r8
    jmp .mark_fill

.mark_fits:
    ; Set mark
    mov rax, [rbx + SRE_State.marks]
    mov [rax + rsi*8], rdx

    ; Update lastmark
    cmp rsi, [rbx + SRE_State.lastmark]
    jle .no_update_lastmark
    mov [rbx + SRE_State.lastmark], rsi
.no_update_lastmark:

    ; Update marks_size
    lea rcx, [rsi + 1]
    cmp rcx, [rbx + SRE_State.marks_size]
    jle .no_update_size
    mov [rbx + SRE_State.marks_size], rcx
.no_update_size:

    ; Update lastindex.  CPython sets it on the *closing* mark of a group and
    ; on no other -- `if (i & 1) state->lastindex = i/2 + 1` -- so mark 1
    ; closes group 1.  Setting it on every mark from 2 up, at i/2, named the
    ; wrong group by one and never named group 1 at all; lastgroup, which
    ; indexes the pattern's indexgroup tuple with it, was therefore always
    ; None.
    test rsi, 1
    jz .done
    mov rax, rsi
    shr rax, 1
    inc rax                     ; group = mark_id / 2 + 1
    mov [rbx + SRE_State.lastindex], rax

.done:
    pop rbx
    leave
    ret

.mark_refuse:
    ; Nothing to set, and nothing to say: a match either succeeds or does
    ; not, and this one will not.  The engine treats an unset mark as -1
    ; already, so leaving it alone is the same answer as never reaching here.
    pop rbx
    leave
    ret
END_FUNC sre_state_set_mark

;; ============================================================================
;; sre_state_get_mark(SRE_State* state, i64 mark_id) -> i64 pos (-1 if unset)
;; ============================================================================
DEF_FUNC_BARE_LOCAL sre_state_get_mark
    ; rdi = state, rsi = mark_id
    cmp rsi, [rdi + SRE_State.marks_size]
    jge .unset
    mov rax, [rdi + SRE_State.marks]
    mov rax, [rax + rsi*8]
    ret
.unset:
    mov rax, -1
    ret
END_FUNC sre_state_get_mark

;; ============================================================================
;; sre_string_len(SRE_State* state) -> i64
;; Get string length in characters.
;; ============================================================================
DEF_FUNC_BARE sre_string_len
    mov rax, [rdi + SRE_State.codepoint_buf]
    test rax, rax
    jnz .unicode_len
    ; ASCII: byte length
    mov rax, [rdi + SRE_State.str_end]
    sub rax, [rdi + SRE_State.str_begin]
    ret
.unicode_len:
    mov rax, [rdi + SRE_State.codepoint_len]
    ret
END_FUNC sre_string_len

;; ============================================================================
;; sre_match(SRE_State* state, u32* pattern) -> 0/1
;; Core recursive match engine.
;;
;; It reports its one error -- the recursion limit -- as 0 with
;; SRE_State.error set and the RuntimeError pending, not through a return
;; value of its own: twenty sites in here recurse and read the answer as a
;; boolean, and a failure is the path that already releases what each holds.
;; A caller outside this file reads the flag after a 0; sre_search does.
;;
;; Frame layout constants
;; ============================================================================
;; sre_match(rdi = state, rsi = pattern, edx = toplevel)
;;
;; toplevel says whether a SUCCESS reached from here is the whole pattern's.
;; It is not: a repeat's body, a lookaround's body and an atomic group's body
;; are each compiled as their own sub-pattern ending in SUCCESS, so the checks
;; that belong to the overall match -- fullmatch's "and it reaches the end",
;; and must_advance -- have to skip them.  Without it re.fullmatch('a*', 'aa')
;; was None: the body's SUCCESS at position 1 was tested against the end of
;; the string and failed, so the repeat could never take a step.
SM_STATE     equ 8
SM_PATTERN   equ 16
SM_TOPLEVEL  equ 24
SM_LASTPOS   equ 32     ; the repeat's last_pos, kept across a body attempt
SM_COUNT     equ 40     ; MAX_UNTIL's ctx->count, kept across a body attempt
SM_PR_SKIP   equ 48     ; POSSESSIVE_REPEAT: skip, min, max, count, the
SM_PR_MIN    equ 56     ; marks saved around one iteration, and the
SM_PR_MAX    equ 64     ; position it started from -- all live across
SM_PR_COUNT  equ 72     ; a body sub-match
SM_PR_MARKS  equ 80
SM_PR_START  equ 88
SM_SAVED_MRK    equ 96
SM_BASE_SP      equ 104    ; state->stack_sp on entry to this sre_match call
SM_VERDICT      equ 112    ; the verdict, across the RepeatContext frees
SM_CUR_INIT_R15 equ 120    ; RepeatContext fence for the current continuation
SM_FRAME_TMP    equ 128    ; scratch across sre_stack_push / ap_free
SM_MFRAME       equ 136    ; + 5 pushes = 176, 16-aligned

DEF_FUNC sre_match, SM_MFRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov [rbp - SM_STATE], rdi
    mov [rbp - SM_PATTERN], rsi
    mov [rbp - SM_TOPLEVEL], edx
    mov r12, rdi               ; r12 = state
    mov rbx, rsi               ; rbx = pc (pattern pointer)
    mov r13, [rdi + SRE_State.str_pos]  ; r13 = current pos
    mov r15, [rdi + SRE_State.repeat_ctx]  ; r15 = repeat ctx
    mov eax, [rdi + SRE_State.stack_sp]
    mov [rbp - SM_BASE_SP], rax
    mov [rbp - SM_CUR_INIT_R15], r15

    ; Once the match has raised, nothing is tried again: see SRE_State.error.
    cmp dword [r12 + SRE_State.error], 0
    jne .aborted

    ; Check recursion depth limit
    mov eax, [r12 + SRE_State.match_depth]
    cmp eax, SRE_MAX_RECURSION
    jge .recursion_error
    inc dword [r12 + SRE_State.match_depth]

.dispatch:
    ; Safepoint check for STW GC/fork during long regex backtracking loops.
    extern stw_requested
    cmp dword [rel stw_requested], 0
    jne .sre_stw_park
    ; The program counter has to be inside the pattern.  The opcode was
    ; bounded and the pc never was, so a crafted program whose last word is
    ; not SUCCESS or FAILURE simply walked off the end of the code array and
    ; kept dispatching on whatever followed it.  _sre.compile() does not
    ; validate its input -- that is the private API test_sre.py feeds by hand,
    ; and the one CPython segfaults on -- so the engine has to.
    mov rax, [r12 + SRE_State.pattern]
    test rax, rax
    jz .pc_unchecked            ; no pattern object: an internal sub-match
    mov rcx, [rax + SRE_PatternObject.code]
    mov rdx, [rax + SRE_PatternObject.code_len]
    shl rdx, 2                  ; words to bytes
    add rdx, rcx                ; one past the end
    cmp rbx, rcx
    jb .op_failure
    cmp rbx, rdx
    jae .op_failure
.pc_unchecked:

    mov eax, [rbx]             ; opcode
    add rbx, 4                 ; advance past opcode

    ; Jump table dispatch
    cmp eax, SRE_OP_COUNT
    jae .op_failure

    lea rcx, [rel .op_table]
    jmp [rcx + rax*8]

.sre_stw_park:
    extern stw_safepoint
    call stw_safepoint
    jmp .dispatch

    align 8
.op_table:
    dq .op_failure              ; 0  FAILURE
    dq .op_success              ; 1  SUCCESS
    dq .op_any                  ; 2  ANY
    dq .op_any_all              ; 3  ANY_ALL
    dq .op_assert               ; 4  ASSERT
    dq .op_assert_not           ; 5  ASSERT_NOT
    dq .op_at                   ; 6  AT
    dq .op_branch               ; 7  BRANCH
    dq .op_category             ; 8  CATEGORY
    dq .op_charset              ; 9  CHARSET
    dq .op_bigcharset           ; 10 BIGCHARSET
    dq .op_groupref             ; 11 GROUPREF
    dq .op_groupref_exists      ; 12 GROUPREF_EXISTS
    dq .op_in                   ; 13 IN
    dq .op_info                 ; 14 INFO
    dq .op_jump                 ; 15 JUMP
    dq .op_literal              ; 16 LITERAL
    dq .op_mark                 ; 17 MARK
    dq .op_max_until            ; 18 MAX_UNTIL
    dq .op_min_until            ; 19 MIN_UNTIL
    dq .op_not_literal           ; 20 NOT_LITERAL
    dq .op_negate               ; 21 NEGATE (only inside IN sets)
    dq .op_range                ; 22 RANGE (only inside IN sets)
    dq .op_repeat               ; 23 REPEAT
    dq .op_repeat_one           ; 24 REPEAT_ONE
    dq .op_subpattern           ; 25 SUBPATTERN
    dq .op_min_repeat_one       ; 26 MIN_REPEAT_ONE
    dq .op_atomic_group         ; 27 ATOMIC_GROUP
    dq .op_possessive_repeat    ; 28 POSSESSIVE_REPEAT
    dq .op_possessive_repeat_one ; 29 POSSESSIVE_REPEAT_ONE
    dq .op_groupref_ignore      ; 30 GROUPREF_IGNORE
    dq .op_in_ignore            ; 31 IN_IGNORE
    dq .op_literal_ignore       ; 32 LITERAL_IGNORE
    dq .op_not_literal_ignore   ; 33 NOT_LITERAL_IGNORE
    dq .op_groupref_ignore      ; 34 GROUPREF_LOC_IGNORE (same as ignore)
    dq .op_in_ignore            ; 35 IN_LOC_IGNORE
    dq .op_literal_ignore       ; 36 LITERAL_LOC_IGNORE
    dq .op_not_literal_ignore   ; 37 NOT_LITERAL_LOC_IGNORE
    dq .op_groupref_uni_ignore  ; 38 GROUPREF_UNI_IGNORE
    dq .op_in_uni_ignore        ; 39 IN_UNI_IGNORE
    dq .op_literal_uni_ignore   ; 40 LITERAL_UNI_IGNORE
    dq .op_not_literal_uni_ignore ; 41 NOT_LITERAL_UNI_IGNORE
    dq .op_range                ; 42 RANGE_UNI_IGNORE (handled in charset)

; --- Opcode implementations ---

.op_failure:
    xor eax, eax
    jmp .return

.op_success:
    ; Only the pattern's own SUCCESS answers to these; a body's does not.
    cmp dword [rbp - SM_TOPLEVEL], 0
    jz .op_success_ok

    ; Check fullmatch: if match_all, pos must == string_len
    cmp dword [r12 + SRE_State.match_all], 0
    jz .os_must_advance
    mov rdi, r12
    call sre_string_len
    cmp r13, rax
    jne .op_failure

.os_must_advance:
    ; The scanning methods set must_advance after an empty match and search
    ; the same position again.  An empty match AT that position is what they
    ; already have, so it is refused here -- which makes the engine keep
    ; backtracking, and is how '.*?' answers 'a' the second time round rather
    ; than '' for ever.
    cmp dword [r12 + SRE_State.must_advance], 0
    jz .op_success_ok
    cmp r13, [r12 + SRE_State.search_origin]
    je .op_failure

.op_success_ok:
    ; Save final position in state
    mov [r12 + SRE_State.str_pos], r13
    mov eax, 1
    jmp .return

.op_any:
    ; Match any character except newline
    mov rdi, r12
    call sre_string_len
    cmp r13, rax
    jge .op_failure
    mov rdi, r12
    mov rsi, r13
    call sre_getchar
    cmp eax, 0x0a              ; '\n'
    je .op_failure
    inc r13
    jmp .dispatch

.op_any_all:
    ; Match any character including newline
    mov rdi, r12
    call sre_string_len
    cmp r13, rax
    jge .op_failure
    inc r13
    jmp .dispatch

.op_at:
    ; AT at_code
    mov edx, [rbx]             ; at_code
    add rbx, 4
    mov rdi, r12
    mov rsi, r13
    call sre_at
    test eax, eax
    jz .op_failure
    jmp .dispatch

.op_literal:
    ; LITERAL ch — match exact character
    mov rdi, r12
    call sre_string_len
    cmp r13, rax
    jge .op_failure
    mov r14d, [rbx]            ; expected char
    add rbx, 4
    mov rdi, r12
    mov rsi, r13
    call sre_getchar
    cmp eax, r14d
    jne .op_failure
    inc r13
    jmp .dispatch

.op_not_literal:
    ; NOT_LITERAL ch — match any character EXCEPT ch
    mov rdi, r12
    call sre_string_len
    cmp r13, rax
    jge .op_failure
    mov r14d, [rbx]
    add rbx, 4
    mov rdi, r12
    mov rsi, r13
    call sre_getchar
    cmp eax, r14d
    je .op_failure
    inc r13
    jmp .dispatch

.op_literal_ignore:
    ; LITERAL_IGNORE ch — case-insensitive literal match
    mov rdi, r12
    call sre_string_len
    cmp r13, rax
    jge .op_failure
    mov r14d, [rbx]
    add rbx, 4
    mov rdi, r12
    mov rsi, r13
    call sre_getchar
    ; Compare lowercase versions
    push rax
    mov edi, eax
    call sre_ascii_tolower
    mov r14d, eax
    pop rax
    mov edi, [rbx - 4]        ; re-read expected
    call sre_ascii_tolower
    cmp r14d, eax
    jne .op_failure
    inc r13
    jmp .dispatch

.op_not_literal_ignore:
    ; NOT_LITERAL_IGNORE ch — case-insensitive not-literal
    mov rdi, r12
    call sre_string_len
    cmp r13, rax
    jge .op_failure
    mov r14d, [rbx]
    add rbx, 4
    mov rdi, r12
    mov rsi, r13
    call sre_getchar
    push rax
    mov edi, eax
    call sre_ascii_tolower
    mov r14d, eax
    pop rax
    mov edi, [rbx - 4]
    call sre_ascii_tolower
    cmp r14d, eax
    je .op_failure
    inc r13
    jmp .dispatch

.op_literal_uni_ignore:
    ; Same as literal_ignore but uses unicode tolower
    mov rdi, r12
    call sre_string_len
    cmp r13, rax
    jge .op_failure
    mov r14d, [rbx]
    add rbx, 4
    mov rdi, r12
    mov rsi, r13
    call sre_getchar
    push rax
    mov edi, eax
    call sre_unicode_tolower
    mov r14d, eax
    pop rax
    mov edi, [rbx - 4]
    call sre_unicode_tolower
    cmp r14d, eax
    jne .op_failure
    inc r13
    jmp .dispatch

.op_not_literal_uni_ignore:
    mov rdi, r12
    call sre_string_len
    cmp r13, rax
    jge .op_failure
    mov r14d, [rbx]
    add rbx, 4
    mov rdi, r12
    mov rsi, r13
    call sre_getchar
    push rax
    mov edi, eax
    call sre_unicode_tolower
    mov r14d, eax
    pop rax
    mov edi, [rbx - 4]
    call sre_unicode_tolower
    cmp r14d, eax
    je .op_failure
    inc r13
    jmp .dispatch

.op_in:
    ; IN skip_offset [set] — match char against character set
    mov rdi, r12
    call sre_string_len
    cmp r13, rax
    jge .op_failure
    mov r14d, [rbx]            ; skip offset (u32 count from after IN)
    add rbx, 4                 ; now at set data
    ; Get current char
    push rbx                   ; save set pointer
    mov rdi, r12
    mov rsi, r13
    call sre_getchar
    pop rdi                    ; set pointer
    mov esi, eax               ; character
    ; Check for NEGATE
    xor r14d, r14d             ; negate flag
    cmp dword [rdi], SRE_OP_NEGATE
    jne .in_no_negate
    mov r14d, 1
    add rdi, 4                 ; skip NEGATE opcode
.in_no_negate:
    push r14                   ; save negate flag
    call sre_charset
    pop r14
    ; Apply negate
    xor eax, r14d
    test eax, eax
    jz .op_failure
    ; Advance pc past the set
    ; rbx = skip_word_addr + 4 (set data start, preserved through calls)
    ; CPython: advance skip words from skip_word position
    mov eax, [rbx - 4]        ; re-read skip value
    lea rbx, [rbx + rax*4 - 4] ; skip_word_addr + skip*4
    inc r13
    jmp .dispatch

.op_in_ignore:
    ; Same as IN but case-insensitive
    mov rdi, r12
    call sre_string_len
    cmp r13, rax
    jge .op_failure
    mov r14d, [rbx]            ; skip offset
    add rbx, 4
    push rbx                   ; save set ptr
    mov rdi, r12
    mov rsi, r13
    call sre_getchar
    ; Lowercase the char for matching
    mov edi, eax
    call sre_ascii_tolower
    pop rdi                    ; set ptr
    mov esi, eax
    xor r14d, r14d
    cmp dword [rdi], SRE_OP_NEGATE
    jne .in_ign_no_neg
    mov r14d, 1
    add rdi, 4
.in_ign_no_neg:
    push r14
    call sre_charset
    pop r14
    xor eax, r14d
    test eax, eax
    jz .op_failure
    ; rbx = skip_word_addr + 4, same fix as .op_in
    mov eax, [rbx - 4]        ; re-read skip
    lea rbx, [rbx + rax*4 - 4] ; skip_word_addr + skip*4
    inc r13
    jmp .dispatch

.op_in_uni_ignore:
    ; Same as IN but case-insensitive using unicode tolower
    mov rdi, r12
    call sre_string_len
    cmp r13, rax
    jge .op_failure
    mov r14d, [rbx]            ; skip offset
    add rbx, 4
    push rbx                   ; save set ptr
    mov rdi, r12
    mov rsi, r13
    call sre_getchar
    ; Lowercase the char for matching (unicode)
    mov edi, eax
    call sre_unicode_tolower
    pop rdi                    ; set ptr
    mov esi, eax
    xor r14d, r14d
    cmp dword [rdi], SRE_OP_NEGATE
    jne .in_uni_ign_no_neg
    mov r14d, 1
    add rdi, 4
.in_uni_ign_no_neg:
    push r14
    call sre_charset
    pop r14
    xor eax, r14d
    test eax, eax
    jz .op_failure
    mov eax, [rbx - 4]        ; re-read skip
    lea rbx, [rbx + rax*4 - 4] ; skip_word_addr + skip*4
    inc r13
    jmp .dispatch

.op_info:
    ; INFO skip ... — skip past info block
    ; rbx points to skip word (already past INFO opcode)
    ; Need to advance skip*4 bytes from here: rbx + skip*4 = INFO + (1+skip)*4
    mov eax, [rbx]             ; skip (u32 words after INFO opcode)
    lea rbx, [rbx + rax*4]    ; advance past info block
    jmp .dispatch

.op_jump:
    ; JUMP offset — relative jump
    ; rbx points to offset word (already past JUMP opcode)
    ; CPython: ctx->pattern += ctx->pattern[0] (from offset word position)
    mov eax, [rbx]             ; offset
    lea rbx, [rbx + rax*4]    ; offset_addr + offset*4 = target
    jmp .dispatch

.op_mark:
    ; MARK mark_id — set mark at current position
    mov esi, [rbx]             ; mark_id
    add rbx, 4
    mov rdi, r12
    mov rdx, r13               ; current position
    push rbx
    call sre_state_set_mark
    pop rbx
    jmp .dispatch

.op_branch:
    ; BRANCH offset1 [pattern1] offset2 [pattern2] ... 0
    ; Try each branch in order
    mov r14, rbx               ; r14 = ptr to first offset

.branch_loop:
    ; r14 is a program counter of its own, and the guard at .dispatch bounds
    ; rbx only.  A crafted BRANCH offset walks this one off the end of the
    ; code array and the read below is where it lands -- the same hole the
    ; dispatch guard was written to close, in the one place that does not go
    ; through it.
    mov rax, [r12 + SRE_State.pattern]
    test rax, rax
    jz .branch_pc_ok
    mov rcx, [rax + SRE_PatternObject.code]
    mov rdx, [rax + SRE_PatternObject.code_len]
    shl rdx, 2
    add rdx, rcx                ; one past the end
    cmp r14, rcx
    jb .op_failure
    lea rax, [r14 + 4]          ; the offset word has to be inside as well
    cmp rax, rdx
    ja .op_failure
.branch_pc_ok:
    mov eax, [r14]             ; offset (0 = end of branches)
    test eax, eax
    jz .op_failure             ; no more branches

    ; Save marks and push a heap continuation frame for this branch.
    mov rdi, r12
    call sre_save_marks
    mov [rbp - SM_SAVED_MRK], rax

    mov rdi, r12
    call sre_stack_push
    mov qword [rax + SRE_MatchFrame.kind], SMF_BRANCH
    mov rcx, [rbp - SM_CUR_INIT_R15]
    mov [rax + SRE_MatchFrame.prev_init_r15], rcx
    mov [rax + SRE_MatchFrame.saved_rbx], r14
    mov [rax + SRE_MatchFrame.saved_r13], r13
    mov [rax + SRE_MatchFrame.saved_r15], r15
    mov rcx, [rbp - SM_SAVED_MRK]
    mov [rax + SRE_MatchFrame.saved_marks], rcx

    mov [rbp - SM_CUR_INIT_R15], r15
    lea rbx, [r14 + 4]         ; pattern after offset
    mov [r12 + SRE_State.str_pos], r13
    jmp .dispatch

.smf_branch_resume:
    test eax, eax
    jnz .smf_marks_ok
    ; Restore marks and try next branch (unless an error aborted matching).
    mov r14, [rcx + SRE_MatchFrame.saved_rbx]
    mov r13, [rcx + SRE_MatchFrame.saved_r13]
    mov r15, [rcx + SRE_MatchFrame.saved_r15]
    mov rdi, [rcx + SRE_MatchFrame.saved_marks]
    mov [rbp - SM_SAVED_MRK], rdi
    mov rsi, r12
    call sre_restore_marks
    mov rdi, [rbp - SM_SAVED_MRK]
    call ap_free
    cmp dword [r12 + SRE_State.error], 0
    jne .op_failure
    mov eax, [r14]
    lea r14, [r14 + rax*4]     ; next branch offset
    jmp .branch_loop

.op_category:
    ; CATEGORY code — match char against category
    mov rdi, r12
    call sre_string_len
    cmp r13, rax
    jge .op_failure
    mov r14d, [rbx]            ; category code
    add rbx, 4
    mov rdi, r12
    mov rsi, r13
    push rbx
    call sre_getchar
    mov edi, r14d
    mov esi, eax
    call sre_category
    pop rbx
    test eax, eax
    jz .op_failure
    inc r13
    jmp .dispatch

.op_charset:
.op_bigcharset:
    ; These should only appear inside IN sets, not at top level
    jmp .op_failure

.op_negate:
.op_range:
    ; These should only appear inside IN sets
    jmp .op_failure

.op_groupref:
    ; GROUPREF group — match same text as group
    mov eax, [rbx]             ; group id
    add rbx, 4
    ; Get group start and end marks
    mov ecx, eax
    shl ecx, 1                 ; mark_start = group * 2
    push rbx
    mov rdi, r12
    mov rsi, rcx
    call sre_state_get_mark
    mov r14, rax               ; group start pos
    cmp r14, -1
    je .groupref_fail
    mov rdi, r12
    lea rsi, [rcx + 1]        ; mark_end = group * 2 + 1
    call sre_state_get_mark
    mov r8, rax                ; group end pos
    cmp r8, -1
    je .groupref_fail

    ; Match characters from group_start..group_end at current pos
    mov rcx, r8
    sub rcx, r14               ; group length
    test rcx, rcx
    jz .groupref_done          ; empty group matches

    ; Check enough chars remain
    mov rdi, r12
    call sre_string_len
    sub rax, r13               ; remaining chars
    cmp rax, rcx
    jb .groupref_fail

    ; Compare char by char
    xor r9d, r9d               ; offset
.groupref_cmp:
    cmp r9, rcx
    jge .groupref_done
    mov rdi, r12
    lea rsi, [r14 + r9]       ; group char index
    push rcx
    push r9
    call sre_getchar
    mov r10d, eax              ; expected char
    pop r9
    pop rcx
    mov rdi, r12
    lea rsi, [r13 + r9]       ; current char index
    push rcx
    push r9
    push r10
    call sre_getchar
    pop r10
    pop r9
    pop rcx
    cmp eax, r10d
    jne .groupref_fail
    inc r9
    jmp .groupref_cmp

.groupref_done:
    pop rbx
    add r13, rcx               ; advance position
    jmp .dispatch
.groupref_fail:
    pop rbx
    jmp .op_failure

.op_groupref_exists:
    ; GROUPREF_EXISTS group jump_offset — conditional
    mov eax, [rbx]             ; group
    mov ecx, [rbx + 4]        ; jump offset (if group not matched)
    add rbx, 8
    ; Check if group is matched (preserve group*2 in r14d across get_mark)
    shl eax, 1
    mov r14d, eax
    push rbx
    push rcx
    mov rdi, r12
    mov esi, r14d
    call sre_state_get_mark
    cmp rax, -1
    je .gre_not_matched
    ; Also check end mark
    mov rdi, r12
    lea esi, [r14 + 1]
    call sre_state_get_mark
    cmp rax, -1
    je .gre_not_matched
    pop rcx
    pop rbx
    ; Group matched — continue with next instruction (true branch)
    jmp .dispatch
.gre_not_matched:
    pop rcx                    ; jump offset
    pop rbx
    ; rbx = group_id_addr + 8 (past both args)
    ; CPython: pattern += skip from group_id position
    lea rbx, [rbx + rcx*4 - 8] ; group_id_addr + skip*4
    jmp .dispatch

.op_subpattern:
    ; SUBPATTERN group_id dir ... — mark group boundaries
    ; Format: SUBPATTERN group_id 0 0 0 (4 args)
    mov eax, [rbx]             ; group_id
    add rbx, 12                ; skip group_id, 0, 0 (3 more u32s past group_id)
    ; The mark operations are handled by MARK opcodes that follow
    jmp .dispatch

.op_repeat_one:
    ; REPEAT_ONE skip min max [pattern] — greedy repeat with single-char body
    ; skip = u32 words from REPEAT_ONE to past the body
    ; min = minimum repeats
    ; max = maximum repeats (SRE_MAXREPEAT for unlimited)
    ;
    ; The counters are 64-bit and every comparison below is SIGNED.  They used
    ; to be 32-bit with the two directions disagreeing, and both halves were
    ; wrong:
    ;
    ;   MAXREPEAT is 0xFFFFFFFF, which as an int32 is -1.  `cmp r9d, r8d /
    ;   jge` therefore read 0 >= -1 as true and skipped the greedy loop
    ;   entirely, so EVERY unbounded quantifier -- *, +, {n,} -- matched its
    ;   minimum and stopped.  `.*` matched nothing.
    ;
    ;   The back-off then did `dec r9d` on a 32-bit counter and tested it with
    ;   an UNSIGNED jb, so 0 - 1 became 0xFFFFFFFF, which is below nothing.
    ;   The loop never terminated on the low side and walked the position
    ;   negative, one byte at a time, until it stepped off the front of the
    ;   mapped page.  That was the segfault on `.*x\Z`.
    ;
    ; Loading a u32 with a 32-bit move zero-extends, so max is 4294967295 as a
    ; signed 64-bit value -- positive, and larger than any real count.
    mov r14d, [rbx]            ; skip
    mov r8d, [rbx + 8]        ; max, zero-extended
    add rbx, 12                ; past skip/min/max, pointing at body pattern

    mov rdi, r12
    mov rsi, rbx
    mov rdx, r13
    mov ecx, r8d
    call sre_item_run
    mov ecx, [rbx - 8]         ; min
    cmp rax, rcx
    jb .op_failure
    mov r9, rax                ; current count
    add r13, rax
    lea rdx, [rbx - 12]       ; skip_word_addr
    mov eax, r14d              ; skip
    lea r14, [rdx + rax*4]    ; tail pattern

    ; Try tail from current position, back off on failure (greedy backtracking)
.ro_tail_loop:
    cmp r9, rcx
    je .ro_tail_direct         ; at minimum: no shorter match to try on failure

    ; What the tail opens with can settle it without an attempt.  The tail has
    ; to be inside the program first: see .dispatch.
    mov rax, [r12 + SRE_State.pattern]
    test rax, rax
    jz .ro_tail_push
    mov rdx, [rax + SRE_PatternObject.code_len]
    shl rdx, 2
    add rdx, [rax + SRE_PatternObject.code]
    lea rax, [r14 + 8]
    sub rdx, rax                ; >= 0: the opcode and one operand are inside
    cmp rdx, -4
    jl .ro_tail_push
    mov eax, [r14]
    cmp eax, SRE_OP_SUCCESS
    je .ro_tail_success
    cmp eax, SRE_OP_LITERAL
    jne .ro_tail_push
    test rdx, rdx
    js .ro_tail_push

    ; A literal: back off to where one is.
    mov rdi, r12
    call sre_string_len
    mov r10, rax
    mov r11d, [r14 + 4]
.ro_tail_literal:
    cmp r13, r10
    jae .ro_tail_back
    mov rsi, r13
    call sre_getchar
    cmp eax, r11d
    je .ro_tail_push
.ro_tail_back:
    dec r13
    dec r9
    cmp r9, rcx
    jne .ro_tail_literal
    jmp .ro_tail_direct

.ro_tail_success:
    ; Nothing follows, so the longest run is the answer -- unless this is the
    ; whole pattern's SUCCESS, which can still refuse a position.
    cmp dword [rbp - SM_TOPLEVEL], 0
    je .ro_tail_direct
    mov eax, [r12 + SRE_State.match_all]
    or eax, [r12 + SRE_State.must_advance]
    jz .ro_tail_direct

.ro_tail_push:

    mov [rbp - SM_COUNT], r9
    mov [rbp - SM_LASTPOS], rcx
    mov rdi, r12
    call sre_save_marks
    mov [rbp - SM_SAVED_MRK], rax

    mov rdi, r12
    call sre_stack_push
    mov qword [rax + SRE_MatchFrame.kind], SMF_RO_TAIL
    mov rcx, [rbp - SM_CUR_INIT_R15]
    mov [rax + SRE_MatchFrame.prev_init_r15], rcx
    mov [rax + SRE_MatchFrame.saved_rbx], r14
    mov [rax + SRE_MatchFrame.saved_r13], r13
    mov [rax + SRE_MatchFrame.saved_r15], r15
    mov rcx, [rbp - SM_SAVED_MRK]
    mov [rax + SRE_MatchFrame.saved_marks], rcx
    mov rcx, [rbp - SM_COUNT]
    mov [rax + SRE_MatchFrame.saved_count], rcx
    mov rcx, [rbp - SM_LASTPOS]
    mov [rax + SRE_MatchFrame.saved_lastpos], rcx

    mov [rbp - SM_CUR_INIT_R15], r15
.ro_tail_direct:
    mov rbx, r14               ; tail pattern
    mov [r12 + SRE_State.str_pos], r13
    jmp .dispatch

.smf_ro_tail_resume:
    test eax, eax
    jnz .smf_marks_ok
    mov r14, [rcx + SRE_MatchFrame.saved_rbx]
    mov r13, [rcx + SRE_MatchFrame.saved_r13]
    mov r15, [rcx + SRE_MatchFrame.saved_r15]
    mov r9, [rcx + SRE_MatchFrame.saved_count]
    mov rax, [rcx + SRE_MatchFrame.saved_lastpos]
    mov [rbp - SM_LASTPOS], rax
    mov [rbp - SM_COUNT], r9
    mov rdi, [rcx + SRE_MatchFrame.saved_marks]
    mov [rbp - SM_SAVED_MRK], rdi
    mov rsi, r12
    call sre_restore_marks
    mov rdi, [rbp - SM_SAVED_MRK]
    call ap_free
    cmp dword [r12 + SRE_State.error], 0
    jne .op_failure
    mov r9, [rbp - SM_COUNT]
    mov rcx, [rbp - SM_LASTPOS]
    ; Back off one single-character body match.
    dec r9
    cmp r9, rcx
    jl .op_failure
    dec r13
    jmp .ro_tail_loop

.op_min_repeat_one:
    ; MIN_REPEAT_ONE skip min max [pattern] — non-greedy repeat
    mov r14d, [rbx]            ; skip
    mov ecx, [rbx + 4]        ; min
    add rbx, 12

    ; Match the minimum, and no more
    test ecx, ecx
    jz .mro_min_done
    mov rdi, r12
    mov rsi, rbx
    mov rdx, r13
    call sre_item_run
    mov ecx, [rbx - 8]         ; min
    cmp rax, rcx
    jb .op_failure
    add r13, rax
.mro_min_done:

    ; Calculate tail: skip_word_addr + skip*4
    mov eax, r14d
    lea r14, [rbx - 12]          ; skip_word_addr
    lea r14, [r14 + rax*4]       ; skip_word_addr + skip*4

    ; Non-greedy: try tail first, then extend
    mov r9d, [rbx - 8]        ; re-read min (ecx may be clobbered)
.mro_tail_loop:
    mov [rbp - SM_COUNT], r9
    mov rdi, r12
    call sre_save_marks
    mov [rbp - SM_SAVED_MRK], rax

    mov rdi, r12
    call sre_stack_push
    mov qword [rax + SRE_MatchFrame.kind], SMF_MRO_TAIL
    mov rcx, [rbp - SM_CUR_INIT_R15]
    mov [rax + SRE_MatchFrame.prev_init_r15], rcx
    mov [rax + SRE_MatchFrame.saved_rbx], rbx
    mov [rax + SRE_MatchFrame.saved_r13], r13
    mov [rax + SRE_MatchFrame.saved_r15], r15
    mov rcx, [rbp - SM_SAVED_MRK]
    mov [rax + SRE_MatchFrame.saved_marks], rcx
    mov rcx, [rbp - SM_COUNT]
    mov [rax + SRE_MatchFrame.saved_count], rcx
    mov [rax + SRE_MatchFrame.saved_lastpos], r14

    mov [rbp - SM_CUR_INIT_R15], r15
    mov rbx, r14
    mov [r12 + SRE_State.str_pos], r13
    jmp .dispatch

.smf_mro_tail_resume:
    test eax, eax
    jnz .smf_marks_ok
    mov rbx, [rcx + SRE_MatchFrame.saved_rbx]
    mov r13, [rcx + SRE_MatchFrame.saved_r13]
    mov r15, [rcx + SRE_MatchFrame.saved_r15]
    mov r14, [rcx + SRE_MatchFrame.saved_lastpos]
    mov rax, [rcx + SRE_MatchFrame.saved_count]
    mov [rbp - SM_COUNT], rax
    mov rdi, [rcx + SRE_MatchFrame.saved_marks]
    mov [rbp - SM_SAVED_MRK], rdi
    mov rsi, r12
    call sre_restore_marks
    mov rdi, [rbp - SM_SAVED_MRK]
    call ap_free
    cmp dword [r12 + SRE_State.error], 0
    jne .op_failure
    ; Try one more body match
    mov r9, [rbp - SM_COUNT]
    mov edx, [rbx - 4]          ; zero-extended u32 max
    cmp r9, rdx
    jge .op_failure
    mov rdi, r12
    mov rsi, rbx               ; body pattern
    mov rdx, r13
    mov ecx, 1
    call sre_item_run
    test rax, rax
    jz .op_failure
    inc r13
    mov r9, [rbp - SM_COUNT]
    inc r9
    jmp .mro_tail_loop

.op_repeat:
    ; REPEAT skip min max — general repeat (body may be multi-char)
    ; Uses REPEAT_CTX for backtracking with MAX_UNTIL/MIN_UNTIL
    mov eax, [rbx]             ; skip
    mov ecx, [rbx + 4]        ; min
    mov r8d, [rbx + 8]        ; max
    add rbx, 12

    ; Create RepeatContext on stack
    ; We'll use a dynamically allocated one for simplicity
    push rbx
    push rcx
    push r8
    mov edi, SRE_RepeatContext_size
    call ap_malloc
    pop r8
    pop rcx
    pop rbx
    ; Initialize count to -1 and last_pos to -1 (matching CPython's sre_lib.h):
    ; MAX_UNTIL increments count before checking (so the first entry sees 0),
    ; and last_pos = -1 prevents the zero-width guard from firing before the
    ; first iteration runs.
    mov qword [rax + SRE_RepeatContext.count], -1
    mov [rax + SRE_RepeatContext.pattern], rbx  ; points to body (after skip/min/max)
    mov [rax + SRE_RepeatContext.prev], r15
    mov qword [rax + SRE_RepeatContext.last_pos], -1

    ; Push onto repeat context chain
    mov r15, rax
    mov [r12 + SRE_State.repeat_ctx], r15

    ; Pattern after REPEAT = skip_word_addr + skip*4
    ; rbx = skip_word_addr + 12 (past skip/min/max)
    ; CPython: ctx->pattern += ctx->pattern[0] from skip_word_addr
    mov eax, [rbx - 12]
    lea rbx, [rbx - 12 + rax*4]

    ; Continue dispatch — MAX_UNTIL or MIN_UNTIL will handle the body
    jmp .dispatch

.op_max_until:
    ; MAX_UNTIL -- greedy repeat body iteration.
    ;
    ; Match CPython's count discipline: rep->count is updated only when
    ; entering a body attempt and restored before entering the tail, keeping
    ; backtracking counts exact on nested repeats like `(a*)+`.
    test r15, r15
    jz .op_failure

    mov rax, [r15 + SRE_RepeatContext.count]
    inc rax
    mov [rbp - SM_COUNT], rax          ; ctx->count; rep->count stays as it was

    ; min at pattern - 8, max at pattern - 4
    mov rcx, [r15 + SRE_RepeatContext.pattern]
    mov r8d, [rcx - 8]
    mov r9d, [rcx - 4]

    cmp rax, r8
    jb .mu_try_body

    ; Enough matches.  Try for one more only when the repeat is not full and
    ; the last iteration was not empty -- the second is the zero-width guard,
    ; and it is a plain compare against the repeat's own last_pos, not against
    ; a saved copy.
    cmp r9d, SRE_MAXREPEAT
    je .mu_greedy_ok
    cmp rax, r9
    jae .mu_try_tail
.mu_greedy_ok:
    cmp r13, [r15 + SRE_RepeatContext.last_pos]
    je .mu_try_tail

    mov [r15 + SRE_RepeatContext.count], rax
    ; last_pos is saved across the attempt and put back on failure.
    mov rdx, [r15 + SRE_RepeatContext.last_pos]
    mov [rbp - SM_LASTPOS], rdx
    mov [r15 + SRE_RepeatContext.last_pos], r13

    mov rdi, r12
    call sre_save_marks
    mov [rbp - SM_SAVED_MRK], rax

    mov rdi, r12
    call sre_stack_push
    mov qword [rax + SRE_MatchFrame.kind], SMF_MU_GREEDY
    mov rcx, [rbp - SM_CUR_INIT_R15]
    mov [rax + SRE_MatchFrame.prev_init_r15], rcx
    mov [rax + SRE_MatchFrame.saved_rbx], rbx
    mov [rax + SRE_MatchFrame.saved_r13], r13
    mov [rax + SRE_MatchFrame.saved_r15], r15
    mov rcx, [rbp - SM_SAVED_MRK]
    mov [rax + SRE_MatchFrame.saved_marks], rcx
    mov rcx, [rbp - SM_COUNT]
    mov [rax + SRE_MatchFrame.saved_count], rcx
    mov rcx, [rbp - SM_LASTPOS]
    mov [rax + SRE_MatchFrame.saved_lastpos], rcx

    mov [rbp - SM_CUR_INIT_R15], r15
    mov rbx, [r15 + SRE_RepeatContext.pattern]
    mov [r12 + SRE_State.str_pos], r13
    jmp .dispatch

.smf_mu_greedy_resume:
    test eax, eax
    jnz .smf_marks_ok
    ; Body failed: marks, last_pos, count and position all go back.
    mov rbx, [rcx + SRE_MatchFrame.saved_rbx]
    mov r13, [rcx + SRE_MatchFrame.saved_r13]
    mov r15, [rcx + SRE_MatchFrame.saved_r15]
    mov rdx, [rcx + SRE_MatchFrame.saved_lastpos]
    mov [r15 + SRE_RepeatContext.last_pos], rdx
    mov rax, [rcx + SRE_MatchFrame.saved_count]
    mov [rbp - SM_COUNT], rax
    dec rax
    mov [r15 + SRE_RepeatContext.count], rax
    mov rdi, [rcx + SRE_MatchFrame.saved_marks]
    mov [rbp - SM_SAVED_MRK], rdi
    mov rsi, r12
    call sre_restore_marks
    mov rdi, [rbp - SM_SAVED_MRK]
    call ap_free
    cmp dword [r12 + SRE_State.error], 0
    jne .op_failure
    jmp .mu_try_tail

.mu_try_body:
    ; count < min: the body is not optional here.
    mov [r15 + SRE_RepeatContext.count], rax
    mov rdi, r12
    call sre_stack_push
    mov qword [rax + SRE_MatchFrame.kind], SMF_MU_REQ
    mov rcx, [rbp - SM_CUR_INIT_R15]
    mov [rax + SRE_MatchFrame.prev_init_r15], rcx
    mov [rax + SRE_MatchFrame.saved_r15], r15
    mov rcx, [rbp - SM_COUNT]
    mov [rax + SRE_MatchFrame.saved_count], rcx

    mov [rbp - SM_CUR_INIT_R15], r15
    mov rbx, [r15 + SRE_RepeatContext.pattern]
    mov [r12 + SRE_State.str_pos], r13
    jmp .dispatch

.smf_req_resume:
    test eax, eax
    jnz .smf_plain_ok
    mov r15, [rcx + SRE_MatchFrame.saved_r15]
    mov rax, [rcx + SRE_MatchFrame.saved_count]
    dec rax
    mov [r15 + SRE_RepeatContext.count], rax
    jmp .op_failure

.mu_try_tail:
    ; Pop the repeat context and try the tail.  rep->count is already what it
    ; was on entry, whichever way control reached here.
    mov [rbp - SM_FRAME_TMP], r15
    mov r15, [r15 + SRE_RepeatContext.prev]
    mov [r12 + SRE_State.repeat_ctx], r15

    mov rdi, r12
    call sre_stack_push
    mov qword [rax + SRE_MatchFrame.kind], SMF_MU_TAIL
    mov rcx, [rbp - SM_CUR_INIT_R15]
    mov [rax + SRE_MatchFrame.prev_init_r15], rcx
    mov rcx, [rbp - SM_FRAME_TMP]
    mov [rax + SRE_MatchFrame.saved_r15], rcx

    mov [rbp - SM_CUR_INIT_R15], r15
    mov [r12 + SRE_State.str_pos], r13
    jmp .dispatch

.smf_mu_tail_resume:
    test eax, eax
    jnz .smf_tail_ok
    ; Restore repeat context.
    mov r15, [rcx + SRE_MatchFrame.saved_r15]
    mov [r12 + SRE_State.repeat_ctx], r15
    jmp .op_failure

.op_min_until:
    ; MIN_UNTIL -- non-greedy repeat body iteration.
    ; The tail is tried first; only when it fails are the bound and the
    ; zero-width guard consulted and the body attempted.
    test r15, r15
    jz .op_failure

    mov rax, [r15 + SRE_RepeatContext.count]
    inc rax
    mov [rbp - SM_COUNT], rax       ; ctx->count; rep->count stays as it was

    mov rcx, [r15 + SRE_RepeatContext.pattern]
    mov r8d, [rcx - 8]        ; min
    cmp rax, r8
    jb .miu_required_body

    ; See if the tail matches.
    mov [rbp - SM_FRAME_TMP], r15
    mov r15, [r15 + SRE_RepeatContext.prev]
    mov [r12 + SRE_State.repeat_ctx], r15

    mov rdi, r12
    call sre_stack_push
    mov qword [rax + SRE_MatchFrame.kind], SMF_MIU_TAIL
    mov rcx, [rbp - SM_CUR_INIT_R15]
    mov [rax + SRE_MatchFrame.prev_init_r15], rcx
    mov [rax + SRE_MatchFrame.saved_rbx], rbx
    mov [rax + SRE_MatchFrame.saved_r13], r13
    mov rcx, [rbp - SM_FRAME_TMP]
    mov [rax + SRE_MatchFrame.saved_r15], rcx
    mov rcx, [rbp - SM_COUNT]
    mov [rax + SRE_MatchFrame.saved_count], rcx

    mov [rbp - SM_CUR_INIT_R15], r15
    mov [r12 + SRE_State.str_pos], r13
    jmp .dispatch

.smf_miu_tail_resume:
    test eax, eax
    jnz .smf_tail_ok
    ; Restore the repeat context, pc, count, and position.
    mov r15, [rcx + SRE_MatchFrame.saved_r15]
    mov [r12 + SRE_State.repeat_ctx], r15
    mov r13, [rcx + SRE_MatchFrame.saved_r13]
    mov rbx, [rcx + SRE_MatchFrame.saved_rbx]
    mov rax, [rcx + SRE_MatchFrame.saved_count]
    mov [rbp - SM_COUNT], rax
    cmp dword [r12 + SRE_State.error], 0
    jne .op_failure

    ; Out of iterations, or the last one matched empty: no body attempt.
    mov rcx, [r15 + SRE_RepeatContext.pattern]
    mov r9d, [rcx - 4]        ; max
    cmp r9d, SRE_MAXREPEAT
    je .miu_bound_ok
    cmp rax, r9
    jae .op_failure
.miu_bound_ok:
    cmp r13, [r15 + SRE_RepeatContext.last_pos]
    je .op_failure

    ; One more iteration of the body, with last_pos and group marks saved.
    mov [r15 + SRE_RepeatContext.count], rax
    mov rdx, [r15 + SRE_RepeatContext.last_pos]
    mov [rbp - SM_LASTPOS], rdx
    mov [r15 + SRE_RepeatContext.last_pos], r13

    mov rdi, r12
    call sre_save_marks
    mov [rbp - SM_SAVED_MRK], rax

    mov rdi, r12
    call sre_stack_push
    mov qword [rax + SRE_MatchFrame.kind], SMF_MIU_BODY
    mov rcx, [rbp - SM_CUR_INIT_R15]
    mov [rax + SRE_MatchFrame.prev_init_r15], rcx
    mov [rax + SRE_MatchFrame.saved_r15], r15
    mov rcx, [rbp - SM_SAVED_MRK]
    mov [rax + SRE_MatchFrame.saved_marks], rcx
    mov rcx, [rbp - SM_COUNT]
    mov [rax + SRE_MatchFrame.saved_count], rcx
    mov rcx, [rbp - SM_LASTPOS]
    mov [rax + SRE_MatchFrame.saved_lastpos], rcx

    mov [rbp - SM_CUR_INIT_R15], r15
    mov rbx, [r15 + SRE_RepeatContext.pattern]
    mov [r12 + SRE_State.str_pos], r13
    jmp .dispatch

.smf_miu_body_resume:
    test eax, eax
    jnz .smf_marks_ok
    mov r15, [rcx + SRE_MatchFrame.saved_r15]
    mov rdx, [rcx + SRE_MatchFrame.saved_lastpos]
    mov [r15 + SRE_RepeatContext.last_pos], rdx
    mov rax, [rcx + SRE_MatchFrame.saved_count]
    dec rax
    mov [r15 + SRE_RepeatContext.count], rax
    mov rdi, [rcx + SRE_MatchFrame.saved_marks]
    mov [rbp - SM_SAVED_MRK], rdi
    mov rsi, r12
    call sre_restore_marks
    mov rdi, [rbp - SM_SAVED_MRK]
    call ap_free
    jmp .op_failure

.miu_required_body:
    ; count < min: the body is not optional here, and no guard applies.
    mov [r15 + SRE_RepeatContext.count], rax
    mov rdi, r12
    call sre_stack_push
    mov qword [rax + SRE_MatchFrame.kind], SMF_MIU_REQ
    mov rcx, [rbp - SM_CUR_INIT_R15]
    mov [rax + SRE_MatchFrame.prev_init_r15], rcx
    mov [rax + SRE_MatchFrame.saved_r15], r15
    mov rcx, [rbp - SM_COUNT]
    mov [rax + SRE_MatchFrame.saved_count], rcx

    mov [rbp - SM_CUR_INIT_R15], r15
    mov rbx, [r15 + SRE_RepeatContext.pattern]
    mov [r12 + SRE_State.str_pos], r13
    jmp .dispatch

.smf_marks_ok:
    mov rdi, [rcx + SRE_MatchFrame.saved_marks]
    call ap_free
.smf_plain_ok:
    mov r13, [r12 + SRE_State.str_pos]
    mov eax, 1
    jmp .return

.smf_tail_ok:
    mov rdi, [rcx + SRE_MatchFrame.saved_r15]
    call ap_free
    mov r13, [r12 + SRE_State.str_pos]
    mov eax, 1
    jmp .return

.op_assert:
    ; ASSERT skip back [pattern] — lookahead and lookbehind
    ;
    ; TWO operand words, not three.  CPython's compiler emits <skip> <back>
    ; and nothing else (_compiler.py's ASSERT_CODES arm), where back is how
    ; far to step the position back before running the body: 0 means
    ; lookahead, a positive count means lookbehind.  There is no direction
    ; word and there is no -1.
    ;
    ; Reading a third word took the body's FIRST OPCODE as "width" and left
    ; the body pointer one word too far, so every positive lookaround
    ; dispatched into the middle of an instruction and failed; and the
    ; `cmp ecx, -1` test could never be true, so lookbehind ran as lookahead
    ; with no step back at all.
    mov r8d, [rbx + 4]        ; back
    add rbx, 8                 ; the body

    ; Stepping back further than the string is a failure, not a wrap.
    cmp r13, r8
    jb .op_failure
    push r13
    push rbx
    sub r13, r8
    mov rdi, r12
    call sre_save_marks
    mov [rbp - SM_SAVED_MRK], rax
    mov [r12 + SRE_State.str_pos], r13
    mov rdi, r12
    mov rsi, rbx               ; assert body pattern
    xor edx, edx               ; a sub-pattern: its SUCCESS is not the match
    call sre_match
    pop rbx
    pop r13
    test eax, eax
    jz .assert_fail_restore
    mov rdi, [rbp - SM_SAVED_MRK]
    call ap_free
    ; An assertion consumes nothing: the position is whatever it was, and the
    ; pattern advances by skip from the skip word.
    mov [r12 + SRE_State.str_pos], r13
    mov eax, [rbx - 8]        ; skip
    lea rbx, [rbx - 8 + rax*4]
    jmp .dispatch
.assert_fail_restore:
    mov rdi, [rbp - SM_SAVED_MRK]
    mov rsi, r12
    call sre_restore_marks
    mov rdi, [rbp - SM_SAVED_MRK]
    call ap_free
    jmp .op_failure

.op_assert_not:
    ; ASSERT_NOT skip back [pattern] — the negative forms.
    mov r8d, [rbx + 4]        ; back
    add rbx, 8                 ; the body

    ; Not enough string to look behind means the pattern cannot be there,
    ; so the negative assertion passes.
    cmp r13, r8
    jb .assert_not_pass
    push r13
    push rbx
    sub r13, r8
    mov rdi, r12
    call sre_save_marks
    mov [rbp - SM_SAVED_MRK], rax
    mov [r12 + SRE_State.str_pos], r13
    mov rdi, r12
    mov rsi, rbx
    xor edx, edx               ; a sub-pattern: its SUCCESS is not the match
    call sre_match
    pop rbx
    pop r13
    push rax                   ; save match result across mark restore
    sub rsp, 8
    mov rdi, [rbp - SM_SAVED_MRK]
    mov rsi, r12
    call sre_restore_marks
    mov rdi, [rbp - SM_SAVED_MRK]
    call ap_free
    add rsp, 8
    pop rax
    test eax, eax
    jnz .op_failure            ; it matched — the negative assertion fails

.assert_not_pass:
    mov [r12 + SRE_State.str_pos], r13
    mov eax, [rbx - 8]        ; skip
    lea rbx, [rbx - 8 + rax*4]
    jmp .dispatch

.op_atomic_group:
    ; ATOMIC_GROUP skip [pattern] — match pattern atomically (no backtracking)
    mov r14d, [rbx]            ; skip
    add rbx, 4
    push r13
    mov [r12 + SRE_State.str_pos], r13
    mov rdi, r12
    mov rsi, rbx               ; body pattern
    xor edx, edx               ; a sub-pattern: its SUCCESS is not the match
    call sre_match
    pop r14                    ; saved pos (discard on success, restore on failure)
    test eax, eax
    jz .atomic_fail
    mov r13, [r12 + SRE_State.str_pos]
    ; Advance past body
    ; rbx = skip_word_addr + 4 (body start)
    ; CPython: ctx->pattern += ctx->pattern[0] from skip_word_addr
    mov eax, [rbx - 4]        ; skip
    lea rbx, [rbx - 4 + rax*4]
    jmp .dispatch
.atomic_fail:
    mov r13, r14               ; restore position
    jmp .op_failure

.op_possessive_repeat:
    ; POSSESSIVE_REPEAT skip min max body SUCCESS tail -- CPython's
    ; SRE_OP_POSSESSIVE_REPEAT.  Each iteration is a sub-match of the body,
    ; whose SUCCESS ends that sub-match only; once the loop stops nothing
    ; backtracks into it.  An iteration that fails must leave no trace: its
    ; marks are put back (LASTMARK_SAVE/MARK_PUSH, MARK_POP/LASTMARK_RESTORE),
    ; or a group the failed attempt opened reads as matched.  And the tail is
    ; one word PAST skip: skip lands on the body's SUCCESS, and dispatching
    ; that ended the whole match right after the body.
    mov eax, [rbx]
    mov [rbp - SM_PR_SKIP], rax
    mov eax, [rbx + 4]
    mov [rbp - SM_PR_MIN], rax
    mov eax, [rbx + 8]
    mov [rbp - SM_PR_MAX], rax
    mov [rbp - SM_PR_START], r13
    mov qword [rbp - SM_PR_COUNT], 0
    add rbx, 12                ; body pattern

    ; The minimum: every one of these has to match.
.pr_min_loop:
    mov rax, [rbp - SM_PR_COUNT]
    cmp rax, [rbp - SM_PR_MIN]
    jge .pr_min_done
    mov [r12 + SRE_State.str_pos], r13
    mov rdi, r12
    mov rsi, rbx
    xor edx, edx               ; a sub-pattern: its SUCCESS is not the match
    call sre_match
    test eax, eax
    jz .pr_fail
    mov r13, [r12 + SRE_State.str_pos]
    inc qword [rbp - SM_PR_COUNT]
    jmp .pr_min_loop
.pr_min_done:

    ; Then greedily up to max, stopping at the first failure or at the first
    ; iteration that matched empty (every later one would too).
.pr_greedy_loop:
    ; 64-bit and signed: MAXREPEAT is 0xFFFFFFFF, which as an int32 is -1,
    ; so a 32-bit `jge` here read "count >= max" as true at once and the
    ; loop never ran.  See op_repeat_one for the whole story.
    mov rax, [rbp - SM_PR_COUNT]
    cmp rax, [rbp - SM_PR_MAX]
    jge .pr_greedy_done
    mov rdi, r12
    call sre_save_marks
    mov [rbp - SM_PR_MARKS], rax
    mov [r12 + SRE_State.str_pos], r13
    mov rdi, r12
    mov rsi, rbx
    xor edx, edx               ; a sub-pattern: its SUCCESS is not the match
    call sre_match
    test eax, eax
    jz .pr_greedy_stop
    mov rdi, [rbp - SM_PR_MARKS]   ; MARK_POP_DISCARD: keep the new marks
    call ap_free
    inc qword [rbp - SM_PR_COUNT]
    mov rax, [r12 + SRE_State.str_pos]
    cmp rax, r13
    mov r13, rax
    je .pr_greedy_done         ; zero-width: no further progress possible
    jmp .pr_greedy_loop
.pr_greedy_stop:
    mov rdi, [rbp - SM_PR_MARKS]   ; MARK_POP + LASTMARK_RESTORE
    mov rsi, r12
    call sre_restore_marks
    mov rdi, [rbp - SM_PR_MARKS]
    call ap_free
.pr_greedy_done:
    mov [r12 + SRE_State.str_pos], r13
    ; CPython: pattern += pattern[0] + 1, from the skip word -- past SUCCESS.
    mov rax, [rbp - SM_PR_SKIP]
    lea rbx, [rbx - 12 + rax*4 + 4]
    jmp .dispatch

.pr_fail:
    mov r13, [rbp - SM_PR_START]
    mov [r12 + SRE_State.str_pos], r13
    jmp .op_failure

.op_possessive_repeat_one:
    ; POSSESSIVE_REPEAT_ONE skip min max item SUCCESS tail.  The item is one
    ; character wide and holds no marks, so a failed attempt has nothing to
    ; undo; skip lands on the tail itself.
    mov rdi, r12
    lea rsi, [rbx + 12]        ; the item
    mov rdx, r13
    mov ecx, [rbx + 8]         ; max
    call sre_item_run
    mov ecx, [rbx + 4]         ; min
    cmp rax, rcx
    jb .op_failure
    add r13, rax
    mov eax, [rbx]
    lea rbx, [rbx + rax*4]     ; skip_word_addr + skip*4: the tail
    jmp .dispatch

.op_groupref_ignore:
    ; GROUPREF_IGNORE group — case-insensitive group reference
    mov eax, [rbx]
    add rbx, 4
    mov ecx, eax
    shl ecx, 1
    push rbx
    mov rdi, r12
    mov rsi, rcx
    call sre_state_get_mark
    mov r14, rax
    cmp r14, -1
    je .gri_fail
    mov rdi, r12
    lea rsi, [rcx + 1]
    call sre_state_get_mark
    mov r8, rax
    cmp r8, -1
    je .gri_fail

    mov rcx, r8
    sub rcx, r14
    test rcx, rcx
    jz .gri_done

    mov rdi, r12
    call sre_string_len
    sub rax, r13
    cmp rax, rcx
    jb .gri_fail

    xor r9d, r9d
.gri_cmp:
    cmp r9, rcx
    jge .gri_done
    push rcx
    push r9
    mov rdi, r12
    lea rsi, [r14 + r9]
    call sre_getchar
    mov edi, eax
    call sre_ascii_tolower
    mov r10d, eax
    pop r9
    push r9
    mov rdi, r12
    lea rsi, [r13 + r9]
    call sre_getchar
    mov edi, eax
    call sre_ascii_tolower
    pop r9
    pop rcx
    cmp eax, r10d
    jne .gri_fail
    inc r9
    jmp .gri_cmp

.gri_done:
    pop rbx
    add r13, rcx
    jmp .dispatch
.gri_fail:
    pop rbx
    jmp .op_failure

.op_groupref_uni_ignore:
    ; GROUPREF_UNI_IGNORE group — case-insensitive group ref (unicode)
    mov eax, [rbx]
    add rbx, 4
    mov ecx, eax
    shl ecx, 1
    push rbx
    mov rdi, r12
    mov rsi, rcx
    call sre_state_get_mark
    mov r14, rax
    cmp r14, -1
    je .grui_fail
    mov rdi, r12
    lea rsi, [rcx + 1]
    call sre_state_get_mark
    mov r8, rax
    cmp r8, -1
    je .grui_fail

    mov rcx, r8
    sub rcx, r14
    test rcx, rcx
    jz .grui_done

    mov rdi, r12
    call sre_string_len
    sub rax, r13
    cmp rax, rcx
    jb .grui_fail

    xor r9d, r9d
.grui_cmp:
    cmp r9, rcx
    jge .grui_done
    push rcx
    push r9
    mov rdi, r12
    lea rsi, [r14 + r9]
    call sre_getchar
    mov edi, eax
    call sre_unicode_tolower
    mov r10d, eax
    pop r9
    push r9
    mov rdi, r12
    lea rsi, [r13 + r9]
    call sre_getchar
    mov edi, eax
    call sre_unicode_tolower
    pop r9
    pop rcx
    cmp eax, r10d
    jne .grui_fail
    inc r9
    jmp .grui_cmp

.grui_done:
    pop rbx
    add r13, rcx
    jmp .dispatch
.grui_fail:
    pop rbx
    jmp .op_failure

.return:
    ; A match that raised is a failure at every level, whatever this one
    ; concluded, so the cleanup below runs all the way up.
    cmp dword [r12 + SRE_State.error], 0
    je .return_verdict
    xor eax, eax
.return_verdict:
    ; On failure, free any RepeatContexts allocated during this continuation.
    test eax, eax
    jnz .return_check_stack
    ; Walk r15 chain and free until we reach SM_CUR_INIT_R15.
.free_repeat_loop:
    cmp r15, [rbp - SM_CUR_INIT_R15]
    je .return_cleanup_done
    test r15, r15
    jz .return_cleanup_done    ; safety: NULL chain end
    mov rdi, r15
    mov r15, [r15 + SRE_RepeatContext.prev]
    mov [rbp - SM_VERDICT], rax
    call ap_free
    mov rax, [rbp - SM_VERDICT]
    jmp .free_repeat_loop
.return_cleanup_done:
    ; Restore state.repeat_ctx to this continuation's fence
    mov [r12 + SRE_State.repeat_ctx], r15
.return_check_stack:
    mov ecx, [r12 + SRE_State.stack_sp]
    cmp rcx, [rbp - SM_BASE_SP]
    jbe .return_ok
    dec ecx
    mov [r12 + SRE_State.stack_sp], ecx
    shl rcx, 6                  ; * SRE_MatchFrame_size (64)
    add rcx, [r12 + SRE_State.stack_base]
    mov rdx, [rcx + SRE_MatchFrame.prev_init_r15]
    mov [rbp - SM_CUR_INIT_R15], rdx
    mov rdx, [rcx + SRE_MatchFrame.kind]
    lea r8, [rel .smf_resume_table]
    jmp [r8 + rdx*8]

align 8
.smf_resume_table:
    dq .smf_branch_resume       ; 0 SMF_BRANCH
    dq .smf_mu_greedy_resume    ; 1 SMF_MU_GREEDY
    dq .smf_req_resume          ; 2 SMF_MU_REQ
    dq .smf_mu_tail_resume      ; 3 SMF_MU_TAIL
    dq .smf_miu_tail_resume     ; 4 SMF_MIU_TAIL
    dq .smf_miu_body_resume     ; 5 SMF_MIU_BODY
    dq .smf_req_resume          ; 6 SMF_MIU_REQ
    dq .smf_ro_tail_resume      ; 7 SMF_RO_TAIL
    dq .smf_mro_tail_resume     ; 8 SMF_MRO_TAIL

.return_ok:
    dec dword [r12 + SRE_State.match_depth]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.recursion_error:
    ; RuntimeError for recursion overflow, set once and flagged in the state.
    lea rdi, [rel exc_RuntimeError_type]
    lea rsi, [rel sre_recursion_err_msg]
    extern set_exception
    call set_exception
    mov dword [r12 + SRE_State.error], 1
.aborted:
    xor eax, eax                ; "no match"; match_depth was not raised
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sre_match

;; ============================================================================
;; sre_save_marks(SRE_State* state) -> void*
;; Save marks snapshot for backtracking. Returns malloc'd buffer, or 0 when no
;; mark is set: sre_restore_marks and ap_free both take that.
;; ============================================================================
DEF_FUNC_LOCAL sre_save_marks, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi               ; state

    mov rcx, [rbx + SRE_State.marks_size]
    test rcx, rcx
    jz .save_empty

    lea rdi, [rcx*8 + 24]     ; marks data + lastmark + lastindex + marks_size
    call ap_malloc
    mov r8, rax

    ; Copy header: marks_size, lastmark, lastindex
    mov rcx, [rbx + SRE_State.marks_size]
    mov [r8], rcx
    mov rcx, [rbx + SRE_State.lastmark]
    mov [r8 + 8], rcx
    mov rcx, [rbx + SRE_State.lastindex]
    mov [r8 + 16], rcx

    ; Copy marks data
    mov rdi, r8
    add rdi, 24
    mov rsi, [rbx + SRE_State.marks]
    mov rdx, [rbx + SRE_State.marks_size]
    shl rdx, 3
    call ap_memcpy

    mov rax, r8
    pop rbx
    leave
    ret

.save_empty:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sre_save_marks

;; ============================================================================
;; sre_restore_marks(rdi = void* saved, rsi = SRE_State* state) -> nothing
;; Restore marks from snapshot.
;; ============================================================================
SRM_S1    equ 8             ; spill slots, by nesting depth
SRM_OLD   equ 16            ; marks_size before the restore
SRM_FRAME equ 16            ; 0 + 16 slots, + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL sre_restore_marks, SRM_FRAME
    push rbx
    push r12
    mov rbx, rsi               ; state
    mov r12, rdi               ; saved data

    ; Restore header
    mov rcx, [rbx + SRE_State.marks_size]
    mov [rbp - SRM_OLD], rcx
    xor ecx, ecx
    test r12, r12
    jnz .restore_header
    mov [rbx + SRE_State.marks_size], rcx
    mov qword [rbx + SRE_State.lastmark], -1
    mov qword [rbx + SRE_State.lastindex], -1
    jmp .restore_done
.restore_header:
    mov rcx, [r12]             ; marks_size
    mov [rbx + SRE_State.marks_size], rcx
    mov rcx, [r12 + 8]        ; lastmark
    mov [rbx + SRE_State.lastmark], rcx
    mov rcx, [r12 + 16]       ; lastindex
    mov [rbx + SRE_State.lastindex], rcx

    ; Restore marks data
    mov rcx, [r12]
    test rcx, rcx
    jz .restore_done

    ; Bounds check: grow marks array if saved size > capacity
    cmp rcx, [rbx + SRE_State.marks_count]
    jbe .restore_fits
    ; Grow: realloc to saved marks_size
    mov [rbp - SRM_S1], rcx
    mov [rbx + SRE_State.marks_count], rcx
    shl rcx, 3                ; bytes
    mov rsi, rcx               ; new size
    mov rdi, [rbx + SRE_State.marks]
    call ap_realloc
    mov [rbx + SRE_State.marks], rax
    mov rcx, [rbp - SRM_S1]

.restore_fits:
    mov rdi, [rbx + SRE_State.marks]
    lea rsi, [r12 + 24]
    mov rdx, rcx
    shl rdx, 3
    mov [rbp - SRM_S1], rcx
    call ap_memcpy
    mov rcx, [rbp - SRM_S1]

.restore_done:
    ; Above the restored size sit the marks the abandoned branch wrote, all
    ; below the old marks_size.  A later mark can raise marks_size back over
    ; them, so they go back to -1 -- which keeps every slot at or above
    ; marks_size reading -1 (see sre_state_reset_marks).
    mov rax, [rbx + SRE_State.marks]
    test rax, rax
    jz .restore_out
    mov rdx, [rbp - SRM_OLD]
.restore_clear:
    cmp rcx, rdx
    jge .restore_out
    mov qword [rax + rcx*8], -1
    inc rcx
    jmp .restore_clear
.restore_out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC sre_restore_marks

;; ============================================================================
;; sre_search(SRE_State* state) -> 0/1
;; Fails: -1
;; Linear scan: try sre_match at each position from pos to endpos.  The -1
;; is the matcher's own exception (SRE_State.error), in all of rax.
;; ============================================================================
SRS_SET    equ 8            ; the INFO block's charset, or 0
SRS_PREFIX equ 16           ; the first character of its prefix, or -1
SRS_FRAME  equ 40           ; + 3 pushes = 64, 16-aligned
DEF_FUNC sre_search, SRS_FRAME
    push rbx
    push r12
    push r13

    mov qword [rbp - SRS_SET], 0
    mov qword [rbp - SRS_PREFIX], -1
    mov r12, rdi               ; state
    mov r13, [rdi + SRE_State.str_pos]  ; starting pos
    mov [r12 + SRE_State.search_origin], r13

    ; Get string length
    mov rdi, r12
    call sre_string_len
    mov rbx, rax               ; rbx = string length (endpos)

    ; Fast-path prefix/anchor bounds from leading INFO / AT opcodes:
    ; - INFO min_len caps the last possible start position (rbx - min_len).
    ; - Leading AT_BEGINNING / AT_BEGINNING_STRING can only match at pos == 0.
    mov rax, [r12 + SRE_State.pattern]
    mov rcx, [rax + SRE_PatternObject.code]
    mov rdx, [rax + SRE_PatternObject.code_len]
    cmp rdx, 5
    jb .search_chk_at
    cmp dword [rcx], SRE_OP_INFO
    jne .search_chk_at
    mov eax, [rcx + 12]        ; min_len
    cmp rax, rbx
    ja .search_fail
    sub rbx, rax               ; max valid start position
    test eax, eax
    jz .search_info_skip       ; an empty match has no first character
    ; What a match can start with: INFO skip flags min max, then either
    ; <prefix length> <prefix skip> <prefix> or a charset.
    mov eax, [rcx + 8]
    test eax, SRE_INFO_PREFIX
    jz .search_info_charset
    cmp rdx, 8
    jb .search_info_skip
    cmp dword [rcx + 20], 0
    je .search_info_skip
    mov eax, [rcx + 28]
    mov [rbp - SRS_PREFIX], rax
    jmp .search_info_skip
.search_info_charset:
    test eax, SRE_INFO_CHARSET
    jz .search_info_skip
    lea rax, [rcx + 20]
    mov [rbp - SRS_SET], rax
.search_info_skip:
    mov eax, [rcx + 4]         ; skip words past INFO
    inc eax
    cmp rax, rdx
    jae .search_loop
    lea rcx, [rcx + rax*4]
    sub rdx, rax
.search_chk_at:
    cmp rdx, 2
    jb .search_loop
    cmp dword [rcx], SRE_OP_AT
    jne .search_loop
    mov eax, [rcx + 4]
    cmp eax, SRE_AT_BEGINNING
    je .search_anchor_zero
    cmp eax, SRE_AT_BEGINNING_STRING
    jne .search_loop
.search_anchor_zero:
    test r13, r13
    jnz .search_fail           ; pos > 0 cannot match ^ / \A
    xor ebx, ebx               ; try only pos == 0

.search_loop:
    cmp r13, rbx
    ja .search_fail

    ; Go to the next character a match can start with.
    mov rdi, r12
    mov rdx, r13
    lea rcx, [rbx + 1]
    xor r8d, r8d
    mov rsi, [rbp - SRS_SET]
    test rsi, rsi
    jz .search_prefix
    call sre_span
    jmp .search_skipped
.search_prefix:
    mov rsi, [rbp - SRS_PREFIX]
    test rsi, rsi
    js .search_attempt
    call sre_char_span
.search_skipped:
    mov r13, rax
    cmp r13, rbx
    ja .search_fail

.search_attempt:
    ; Reset marks for each attempt
    mov rdi, r12
    call sre_state_reset_marks
    mov [r12 + SRE_State.str_pos], r13
    mov [r12 + SRE_State.str_start], r13

    ; Try match at current position
    mov rdi, r12
    mov rsi, [r12 + SRE_State.pattern]
    mov rsi, [rsi + SRE_PatternObject.code]
    mov edx, 1                 ; toplevel: this SUCCESS ends the pattern
    call sre_match
    test eax, eax
    jnz .search_found
    cmp dword [r12 + SRE_State.error], 0
    jne .search_raised

    inc r13
    jmp .search_loop

.search_raised:
    mov rax, -1
    pop r13
    pop r12
    pop rbx
    leave
    ret

.search_found:
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    leave
    ret

.search_fail:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sre_search


;; ============================================================================
;; sre_utf8_codepoint_to_byte(char* str, i64 byte_len, i64 target_cp_idx,
;;                             i64 start_byte, i64 start_cp_idx) -> i64 byte_offset
;; Walk UTF-8 bytes from (start_byte, start_cp_idx) until codepoint count
;; reaches target_cp_idx. Returns the byte offset.
;; rdi = string start, rsi = total byte length, rdx = target codepoint index,
;; rcx = starting byte offset, r8 = starting codepoint index
;; Returns: value (byte offset at target codepoint in rax)
;; ============================================================================
DEF_FUNC_BARE sre_utf8_codepoint_to_byte
    mov rax, rcx               ; byte offset
    mov r9, r8                 ; codepoint count
.u8walk:
    cmp r9, rdx
    jge .u8done
    cmp rax, rsi
    jge .u8done
    movzx r10d, byte [rdi + rax]
    cmp r10b, 0x80
    jb .u8_1
    cmp r10b, 0xe0
    jb .u8_2
    cmp r10b, 0xf0
    jb .u8_3
    add rax, 4
    jmp .u8inc
.u8_1:
    inc rax
    jmp .u8inc
.u8_2:
    add rax, 2
    jmp .u8inc
.u8_3:
    add rax, 3
.u8inc:
    inc r9
    jmp .u8walk
.u8done:
    ret
END_FUNC sre_utf8_codepoint_to_byte

section .rodata
; (category tables are inline in sre_category above)
sre_recursion_err_msg: db "maximum recursion limit exceeded in regex", 0
