;; ============================================================================
;; traceback.asm -- the code object's side tables, and traceback rendering
;;
;; Both compressed tables CPython hangs off a code object are decoded here:
;; co_linetable, for the line a traceback names, and co_exceptiontable, for
;; the handler the unwinder jumps to.  They are different encodings of the
;; same idea -- a varint stream indexed by instruction offset -- and the two
;; varint readers below are siblings.
;;
;; Python 3.12 stores locations in co_linetable using the PEP 626 format: each
;; entry begins with a byte 0x80 | (code << 3) | (length - 1), where `length`
;; is how many code units the entry covers and `code` selects what follows.
;; Only the line delta matters here; the column fields are decoded far enough
;; to be skipped.
;;
;;   code 0-9   short form, one trailing byte, line delta 0
;;   code 10-12 one-line form, two trailing bytes, line delta = code - 10
;;   code 13    no columns, one signed varint line delta
;;   code 14    long form, signed varint line delta then three varints
;;   code 15    no location at all
;;
;; The renderer walks the chain a raise builds -- newest entry at the head, so
;; tb_next order is outermost first, "most recent call last" -- and prints what
;; CPython's default excepthook prints, including the __cause__ / __context__
;; preamble.
;; ============================================================================

%include "object.inc"
%include "macros.inc"
%include "value.inc"
%include "opcodes.inc"

extern dict_get
extern sys_write
extern sys_open
extern sys_read
extern sys_close
extern obj_str
extern str_type
extern ap_strcmp
extern tuple_type
extern obj_decref
extern str_type
extern none_singleton
extern exc_SyntaxError_type
extern exc_isinstance
extern ap_memcpy
extern obj_dealloc
extern traceback_type
extern ap_malloc
extern gc_alloc
extern gc_track
extern frameobj_for

TB_CHUNK equ 4096
TB_LINE  equ 1024
TB_PATH  equ 4096

section .text

;; ============================================================================
;; tb_read_varint(r8 = cursor) -> ecx = varint, r8 = advanced cursor
;; Reads a PEP 626 varint.  rax, rdx, rsi, r9, r10 are preserved; r11 is clobbered.
;; ============================================================================
DEF_FUNC_BARE tb_read_varint
    push rax
    push rdx
    xor eax, eax                    ; accumulated value
    xor edx, edx                    ; shift
.rv_loop:
    movzx r11d, byte [r8]
    inc r8
    and r11d, 63
    push rcx
    mov ecx, edx
    shl r11, cl
    pop rcx
    or rax, r11
    add edx, 6
    movzx r11d, byte [r8 - 1]
    test r11d, 64
    jnz .rv_loop
    mov ecx, eax
    pop rdx
    pop rax
    ret
END_FUNC tb_read_varint

;; ============================================================================
;; tb_read_svarint(r8 = cursor) -> ecx = signed varint, r8 = advanced cursor
;; ============================================================================
DEF_FUNC_BARE tb_read_svarint
    call tb_read_varint
    mov r11d, ecx
    shr ecx, 1
    test r11d, 1
    jz .sv_done
    neg ecx
.sv_done:
    ret
END_FUNC tb_read_svarint

;; ============================================================================
;; code_addr2line(rdi = PyCodeObject*, rsi = instruction offset in code units)
;;   -> eax = line number and [r10, r11) = entry's code-unit range,
;;      or all zero when the table does not cover the offset
;; ============================================================================
DEF_FUNC_BARE code_addr2line
    mov r8, [rdi + PyCodeObject.co_linetable]
    test r8, r8
    jz .a2l_none
    mov eax, [rdi + PyCodeObject.co_firstlineno]    ; running line
    mov r9, [r8 + PyBytesObject.ob_size]
    lea r8, [r8 + PyBytesObject.data]               ; cursor
    add r9, r8                                      ; end
    xor r10d, r10d                                  ; code-unit offset of entry

.a2l_entry:
    cmp r8, r9
    jae .a2l_none
    movzx ecx, byte [r8]
    inc r8
    test cl, 0x80
    jz .a2l_none                                    ; desynchronised
    mov edx, ecx
    and edx, 7
    inc edx                                         ; edx = length in units
    shr ecx, 3
    and ecx, 0x0f                                   ; ecx = code

    cmp ecx, 15
    je .a2l_check                                   ; no location, delta 0
    cmp ecx, 14
    je .a2l_long
    cmp ecx, 13
    je .a2l_nocol
    cmp ecx, 10
    jb .a2l_short
    sub ecx, 10                                     ; one-line form
    add eax, ecx
    add r8, 2
    jmp .a2l_check

.a2l_short:
    inc r8
    jmp .a2l_check

.a2l_nocol:
    call tb_read_svarint
    add eax, ecx
    jmp .a2l_check

.a2l_long:
    call tb_read_svarint
    push rcx                                        ; line delta
    call tb_read_varint                             ; end line delta
    call tb_read_varint                             ; start column + 1
    call tb_read_varint                             ; end column + 1
    pop rcx
    add eax, ecx

.a2l_check:
    cmp rsi, r10
    jb .a2l_advance
    lea r11, [r10 + rdx]
    cmp rsi, r11
    jae .a2l_advance
    ret                                             ; eax = line

.a2l_advance:
    add r10, rdx
    jmp .a2l_entry

.a2l_none:
    xor eax, eax
    xor r10d, r10d
    xor r11d, r11d
    ret
END_FUNC code_addr2line

;; ============================================================================
;; code_addr2line_strict(rdi = PyCodeObject*, rsi = instruction offset in code units)
;;   -> eax = line number (>= 0, including explicit line 0 for empty modules),
;;            or -1 for PY_CODE_LOCATION_INFO_NONE (code 15) / uncovered
;; ============================================================================
global code_addr2line_strict
DEF_FUNC_BARE code_addr2line_strict
    mov r8, [rdi + PyCodeObject.co_linetable]
    test r8, r8
    jz .a2ls_none
    mov eax, [rdi + PyCodeObject.co_firstlineno]
    mov r9, [r8 + PyBytesObject.ob_size]
    lea r8, [r8 + PyBytesObject.data]
    add r9, r8
    xor r10d, r10d

.a2ls_entry:
    cmp r8, r9
    jae .a2ls_none
    movzx ecx, byte [r8]
    inc r8
    test cl, 0x80
    jz .a2ls_none
    mov edx, ecx
    and edx, 7
    inc edx
    shr ecx, 3
    and ecx, 0x0f

    cmp ecx, 15
    je .a2ls_none_entry
    cmp ecx, 14
    je .a2ls_long
    cmp ecx, 13
    je .a2ls_nocol
    cmp ecx, 10
    jb .a2ls_short
    sub ecx, 10
    add eax, ecx
    add r8, 2
    jmp .a2ls_check

.a2ls_short:
    inc r8
    jmp .a2ls_check

.a2ls_nocol:
    call tb_read_svarint
    add eax, ecx
    jmp .a2ls_check

.a2ls_long:
    call tb_read_svarint
    push rcx
    call tb_read_varint
    call tb_read_varint
    call tb_read_varint
    pop rcx
    add eax, ecx

.a2ls_check:
    cmp rsi, r10
    jb .a2ls_advance
    lea r11, [r10 + rdx]
    cmp rsi, r11
    jae .a2ls_advance
    ret

.a2ls_none_entry:
    cmp rsi, r10
    jb .a2ls_advance
    lea r11, [r10 + rdx]
    cmp rsi, r11
    jae .a2ls_advance
.a2ls_none:
    mov eax, -1
    ret

.a2ls_advance:
    add r10, rdx
    jmp .a2ls_entry
END_FUNC code_addr2line_strict

;; ============================================================================
;; code_find_line_offset(rdi = PyCodeObject*, rsi = want_line)
;;   -> rax = first non-RESUME code-unit offset matching want_line (or -1),
;;      rdx = min_line seen (or 0x7FFFFFFF)
;; Single O(L) pass over co_linetable (never O(N^2) on huge functions).
;; ============================================================================
global code_find_line_offset
DEF_FUNC_BARE code_find_line_offset
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi                ; code object
    mov r12, rsi                ; want_line
    mov r13d, 0x7FFFFFFF        ; min_line
    mov r14, -1                 ; best target_off (-1 = not found; callee-saved!)

    mov r8, [rbx + PyCodeObject.co_linetable]
    test r8, r8
    jz .cflo_done
    mov eax, [rbx + PyCodeObject.co_firstlineno]
    mov r9, [r8 + PyBytesObject.ob_size]
    lea r8, [r8 + PyBytesObject.data]
    add r9, r8
    xor r10d, r10d              ; current code-unit offset

.cflo_entry:
    cmp r8, r9
    jae .cflo_done
    movzx ecx, byte [r8]
    inc r8
    test cl, 0x80
    jz .cflo_done
    mov edx, ecx
    and edx, 7
    inc edx                     ; length in code units
    shr ecx, 3
    and ecx, 0x0f

    cmp ecx, 15
    je .cflo_advance            ; NO_LINE: skip
    cmp ecx, 14
    je .cflo_long
    cmp ecx, 13
    je .cflo_nocol
    cmp ecx, 10
    jb .cflo_short
    sub ecx, 10
    add eax, ecx
    add r8, 2
    jmp .cflo_check
.cflo_short:
    inc r8
    jmp .cflo_check
.cflo_nocol:
    call tb_read_svarint
    add eax, ecx
    jmp .cflo_check
.cflo_long:
    call tb_read_svarint
    push rcx
    call tb_read_varint
    call tb_read_varint
    call tb_read_varint
    pop rcx
    add eax, ecx

.cflo_check:
    ; Check each unit in [r10, r10 + rdx) skipping OP_RESUME.
    movsxd rcx, eax             ; rcx = current line
    test rcx, rcx
    jle .cflo_advance
    lea rsi, [rbx + PyCodeObject.co_code]
    push r10
    push rdx
.cflo_unit:
    test rdx, rdx
    jz .cflo_unit_done
    cmp byte [rsi + r10*2], OP_RESUME
    je .cflo_unit_next
    cmp rcx, r13
    jge .cflo_chk_want
    mov r13, rcx
.cflo_chk_want:
    cmp r14, -1
    jne .cflo_unit_done         ; already found target & updated min_line
    cmp rcx, r12
    jne .cflo_unit_done         ; rest of this entry has same line
    mov r14, r10
    jmp .cflo_unit_done
.cflo_unit_next:
    inc r10
    dec rdx
    jmp .cflo_unit
.cflo_unit_done:
    pop rdx
    pop r10
.cflo_advance:
    add r10, rdx
    jmp .cflo_entry

.cflo_done:
    mov rax, r14
    mov rdx, r13
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
END_FUNC code_find_line_offset

;; ============================================================================
;; code_addr2location(rdi = PyCodeObject*, rsi = offset in code units,
;;                    rdx = out: four qwords, start_line, end_line,
;;                                start_col, end_col)
;;   -> eax = 1 when the table covers the offset, 0 otherwise
;;
;; code_addr2location_at takes a fourth argument: rcx = a three-word RESUME
;; cursor owned by the caller, or 0 for none.  A walk that asks about
;; ascending offsets -- which is what co_lines() and co_positions() do, once
;; per code unit -- otherwise rescans the table from byte zero every time, so
;; listing a code object's lines costs the SQUARE of its length.  For the
;; hundred-thousand-line function CPython's test_jump_extended_args_for_iter
;; builds, that is not slow but indefinite: unittest formats the failure's
;; traceback through co_positions(), and the whole module timed out, so none
;; of its 438 tests ran.  CPython walks the table once.
;;
;; The cursor holds the state at the START of the entry last matched -- byte
;; cursor, that entry's code-unit offset, and the running line before its
;; delta was applied -- so resuming re-decodes that entry and moves forward
;; from it; the next offset asked about is usually still inside it.  Asking
;; about an offset BELOW the cursor is still correct: the scan starts over.
;; Zero the three words before the first call; that means "no state yet".
;;
;; It lives in the CALLER's frame deliberately, not on the code object and not
;; in a global.  A cursor that outlives its walk would have to be invalidated
;; when the code object dies, and an address is reused where a version is not:
;; a stale cursor whose code pointer matches a new object at the same address
;; decodes another table's bytes.  One that cannot outlive the loop cannot go
;; stale.
;;
;; The same walk as code_addr2line, keeping the columns this time.  The
;; columns are BYTE offsets into the source line, zero-based; -1 means the
;; entry does not carry them, which is what CPython reports for a NO_COLUMNS
;; or NONE entry and what makes it skip the caret line.
;;
;; The five entry shapes, from CPython's Objects/locations.md:
;;   code 0-9   one byte follows: col = code*8 + (b >> 4),
;;              end_col = col + (b & 15); same line
;;   code 10-12 two raw bytes: col, end_col; line delta = code - 10
;;   code 13    signed varint line delta; no columns
;;   code 14    signed varint line delta, then end-line delta, col+1, end_col+1
;;   code 15    no location at all
;; ============================================================================
A2C_OUT   equ 8
A2C_LINE  equ 16
A2C_STATE equ 24            ; the caller's resume cursor, or 0
A2C_SCUR  equ 32            ; byte cursor at the current entry's first byte
A2C_SOFF  equ 40            ; that entry's code-unit offset
A2C_SLINE equ 48            ; the running line before that entry's delta
A2C_FRAME equ 64            ; + 4 pushes = 96, 16-aligned

DEF_FUNC code_addr2location
    xor ecx, ecx                ; no resume cursor
    leave
    jmp code_addr2location_at
END_FUNC code_addr2location

;; ============================================================================
;; code_addr2location_at(rdi = PyCodeObject*, rsi = offset in code units,
;;                       rdx = out: four qwords, rcx = a three-word resume
;;                       cursor owned by the caller, or 0)
;;   -> eax = 1 when the table covers the offset, 0 otherwise
;;
;; The body of both.  See code_addr2location above for what the cursor is for
;; and why it belongs to the caller.
;; ============================================================================
global code_addr2location_at
DEF_FUNC code_addr2location_at, A2C_FRAME
    mov [rbp - A2C_STATE], rcx
    push rbx
    push r12
    push r13
    push r14
    mov [rbp - A2C_OUT], rdx
    mov qword [rdx], -1
    mov qword [rdx + 8], -1
    mov qword [rdx + 16], -1
    mov qword [rdx + 24], -1

    test rdi, rdi
    jz .a2c_none
    mov r14, [rdi + PyCodeObject.co_linetable]
    test r14, r14
    jz .a2c_none
    mov rax, [r14 + PyObject.ob_type]
    extern bytes_type
    lea rcx, [rel bytes_type]
    cmp rax, rcx
    jne .a2c_none

    mov eax, [rdi + PyCodeObject.co_firstlineno]
    mov [rbp - A2C_LINE], rax
    mov r9, [r14 + PyBytesObject.ob_size]
    lea r8, [r14 + PyBytesObject.data]          ; cursor
    add r9, r8                                  ; end
    xor r10d, r10d                              ; code-unit offset of entry

    ; Resume, when the caller kept a cursor and is asking at or after the entry
    ; it left off at.  A cursor from another table fails the range test and a
    ; backwards question fails the offset test; both start over, which is
    ; correct, only slower.
    mov rcx, [rbp - A2C_STATE]
    test rcx, rcx
    jz .a2c_entry
    mov rax, [rcx]
    cmp rax, r8
    jb .a2c_entry
    cmp rax, r9
    jae .a2c_entry
    cmp rsi, [rcx + 8]
    jb .a2c_entry
    mov r8, rax
    mov r10, [rcx + 8]
    mov rax, [rcx + 16]
    mov [rbp - A2C_LINE], rax

.a2c_entry:
    ; Where this entry begins, so a hit hands back a cursor that re-decodes it
    ; rather than one already past it.
    mov [rbp - A2C_SCUR], r8
    mov [rbp - A2C_SOFF], r10
    mov rax, [rbp - A2C_LINE]
    mov [rbp - A2C_SLINE], rax
    cmp r8, r9
    jae .a2c_none
    movzx ecx, byte [r8]
    inc r8
    test cl, 0x80
    jz .a2c_none                                ; desynchronised
    mov edx, ecx
    and edx, 7
    inc edx                                     ; edx = length in code units
    shr ecx, 3
    and ecx, 0x0f                               ; ecx = code
    mov ebx, ecx                                ; ebx = code, kept across reads

    xor r12d, r12d                              ; start col, or -1
    xor r13d, r13d                              ; end col, or -1
    mov r12d, -1
    mov r13d, -1

    cmp ebx, 15
    je .a2c_check                               ; no location: line delta 0
    cmp ebx, 14
    je .a2c_long
    cmp ebx, 13
    je .a2c_nocol
    cmp ebx, 10
    jb .a2c_short

    ; one-line form: two raw column bytes, line delta in the code
    lea eax, [rbx - 10]
    add [rbp - A2C_LINE], eax
    movzx r12d, byte [r8]
    movzx r13d, byte [r8 + 1]
    add r8, 2
    jmp .a2c_check

.a2c_short:
    movzx eax, byte [r8]
    inc r8
    mov r12d, ebx
    shl r12d, 3                                 ; code * 8
    mov ecx, eax
    shr ecx, 4
    add r12d, ecx                               ; start column
    mov r13d, eax
    and r13d, 15
    add r13d, r12d                              ; end column
    jmp .a2c_check

.a2c_nocol:
    call tb_read_svarint
    add [rbp - A2C_LINE], ecx
    jmp .a2c_check

.a2c_long:
    call tb_read_svarint
    add [rbp - A2C_LINE], ecx
    call tb_read_varint
    mov r12d, ecx                               ; end line delta, for now
    call tb_read_varint
    mov r13d, ecx                               ; start column + 1
    call tb_read_varint                         ; end column + 1
    ; Fold the three into place below; r12 is the end-line delta here, so it
    ; is dealt with at .a2c_hit rather than in the common tail.
    mov eax, r12d
    mov r12d, r13d
    dec r12d                                    ; -1 when the field was 0
    mov r13d, ecx
    dec r13d
    push rax                                    ; the end-line delta
    jmp .a2c_check_long

.a2c_check_long:
    cmp rsi, r10
    jb .a2c_advance_long
    lea r11, [r10 + rdx]
    cmp rsi, r11
    jae .a2c_advance_long
    pop rax
    mov rdx, [rbp - A2C_OUT]
    mov rcx, [rbp - A2C_LINE]
    mov [rdx], rcx
    add rax, rcx
    mov [rdx + 8], rax                          ; end line
    movsxd rax, r12d
    mov [rdx + 16], rax
    movsxd rax, r13d
    mov [rdx + 24], rax
    mov eax, 1
    jmp .a2c_hit
.a2c_advance_long:
    pop rax
    add r10, rdx
    jmp .a2c_entry

.a2c_check:
    cmp rsi, r10
    jb .a2c_advance
    lea r11, [r10 + rdx]
    cmp rsi, r11
    jae .a2c_advance
    mov rdx, [rbp - A2C_OUT]
    cmp ebx, 15
    je .a2c_out_none                            ; no location for this range
    mov rcx, [rbp - A2C_LINE]
    mov [rdx], rcx
    mov [rdx + 8], rcx                          ; every other form is one line
    movsxd rax, r12d
    mov [rdx + 16], rax
    movsxd rax, r13d
    mov [rdx + 24], rax
    mov eax, 1
    jmp .a2c_hit

.a2c_advance:
    add r10, rdx
    jmp .a2c_entry

.a2c_out_none:
    mov eax, 1
    jmp .a2c_hit
.a2c_none:
    xor eax, eax
    jmp .a2c_out

.a2c_hit:
    ; Hand the cursor back, so the caller's next question resumes here.
    mov rcx, [rbp - A2C_STATE]
    test rcx, rcx
    jz .a2c_out
    mov rdx, [rbp - A2C_SCUR]
    mov [rcx], rdx
    mov rdx, [rbp - A2C_SOFF]
    mov [rcx + 8], rdx
    mov rdx, [rbp - A2C_SLINE]
    mov [rcx + 16], rdx

.a2c_out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC code_addr2location_at

;; ============================================================================
;; traceback_here(rdi = exception, rsi = code object, rdx = lasti in bytes,
;;                rcx = live PyFrame* or 0) -> nothing
;; Prepends a frame to the exception's traceback, as PyTraceBack_Here does.
;; ============================================================================
TH_EXC    equ 8
TH_CODE   equ 16
TH_LASTI  equ 24
TH_FRM    equ 32
TH_TB     equ 40
TH_OLDEXC equ 48
TH_FRAME  equ 48             ; + 0 pushes = 48, 16-aligned
DEF_FUNC traceback_here, TH_FRAME
    mov [rbp - TH_EXC], rdi
    mov [rbp - TH_CODE], rsi
    mov [rbp - TH_LASTI], rdx
    mov [rbp - TH_FRM], rcx

    ; Protect the in-flight exception across gc_alloc / frameobj_for / gc_track
    ; so a triggered GC collection running finalizers cannot collide with it.
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - TH_OLDEXC], rax
    mov qword [gs:ThreadState.current_exception], 0

    mov edi, PyTracebackObject_size
    lea rsi, [rel traceback_type]
    call gc_alloc
    mov qword [rax + PyTracebackObject.tb_lineno], 0
    mov qword [rax + PyTracebackObject.tb_frame], 0

    mov rcx, [rbp - TH_EXC]
    mov rdx, [rcx + PyExceptionObject.exc_tb]
    mov [rax + PyTracebackObject.tb_next], rdx      ; adopts the old chain
    mov rdx, [rbp - TH_CODE]
    mov [rax + PyTracebackObject.tb_code], rdx
    mov rdx, [rbp - TH_LASTI]
    mov [rax + PyTracebackObject.tb_lasti], rdx
    mov [rcx + PyExceptionObject.exc_tb], rax
    mov [rbp - TH_TB], rax

    mov rdi, [rbp - TH_CODE]
    test rdi, rdi
    jz .th_no_code
    ; The code object must outlive the frame it came from.
    INCREF rdi
    mov rsi, [rbp - TH_LASTI]
    test rsi, rsi
    js .th_no_code
    sar rsi, 1                      ; byte offset -> code units
    call code_addr2line
    movsx rax, eax
    mov rcx, [rbp - TH_TB]
    mov [rcx + PyTracebackObject.tb_lineno], rax
.th_no_code:
    mov rdi, [rbp - TH_FRM]
    test rdi, rdi
    jz .th_track
    call frameobj_for
    mov rcx, [rbp - TH_TB]
    mov [rcx + PyTracebackObject.tb_frame], rax     ; takes over owned ref
.th_track:
    mov rdi, [rbp - TH_TB]
    call gc_track

    ; Restore the in-flight exception (discarding any transient error).
    mov rax, [rbp - TH_OLDEXC]
    mov rdi, [gs:ThreadState.current_exception]
    mov [gs:ThreadState.current_exception], rax
    test rdi, rdi
    jz .th_done
    call obj_decref
.th_done:
    leave
    ret
END_FUNC traceback_here

;; ============================================================================
;; tb_write(rdi = buf, rsi = len) -> nothing (writes to sink or stderr)
;; ============================================================================
DEF_FUNC_BARE tb_write
    mov rax, [gs:ThreadState.tb_output_sink]
    test rax, rax
    jnz tb_write_stream
    mov rdx, rsi
    mov rsi, rdi
    mov edi, 2
    jmp sys_write
END_FUNC tb_write

;; tb_write_stream(rdi = bytes, rsi = length, rax = owned-by-caller sink) -> void
;; A custom write may run Python. Keep nested reports off this sink and
;; restore the pending exception even if the write failed.
TWS_BUF   equ 8
TWS_LEN   equ 16
TWS_SINK  equ 24
TWS_EXC   equ 32
TWS_FRAME equ 32
DEF_FUNC_LOCAL tb_write_stream, TWS_FRAME
    lea rcx, [rel none_singleton]
    cmp rax, rcx
    je .tws_done
    mov [rbp - TWS_BUF], rdi
    mov [rbp - TWS_LEN], rsi
    mov [rbp - TWS_SINK], rax
    mov qword [gs:ThreadState.tb_output_sink], 0
    extern exc_fetch
    call exc_fetch
    mov [rbp - TWS_EXC], rax
    mov rdi, [rbp - TWS_SINK]
    mov rsi, [rbp - TWS_BUF]
    mov rdx, [rbp - TWS_LEN]
    extern print_sink_write
    call print_sink_write
    mov rdi, [rbp - TWS_EXC]
    extern exc_restore
    call exc_restore
    mov rax, [rbp - TWS_SINK]
    mov [gs:ThreadState.tb_output_sink], rax
.tws_done:
    leave
    ret
END_FUNC tb_write_stream

;; ============================================================================
;; tb_write_cstr(rdi = NUL-terminated string) -> nothing
;; ============================================================================
DEF_FUNC tb_write_cstr, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    xor ecx, ecx
.len:
    cmp byte [rbx + rcx], 0
    je .have
    inc rcx
    jmp .len
.have:
    mov rdi, rbx
    mov rsi, rcx
    call tb_write
    pop rbx
    leave
    ret
END_FUNC tb_write_cstr

;; ============================================================================
;; tb_write_str(rdi = PyStrObject* or NULL) -> nothing (writes nothing for a non-str)
;; ============================================================================
DEF_FUNC tb_write_str
    test rdi, rdi
    jz .ws_out
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    jne .ws_out
    mov rsi, [rdi + PyStrObject.ob_size]
    add rdi, PyStrObject.data
    call tb_write
.ws_out:
    leave
    ret
END_FUNC tb_write_str

;; ============================================================================
;; tb_drop_pending() -> nothing
;; Releases whatever became pending while a report was being written.  The
;; report runs Python (a __str__, a file's write, a getattr) with the
;; exception being reported already taken out of the global, and a failure
;; in one step must not be left pending for the next.
;; ============================================================================
DEF_FUNC tb_drop_pending
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .tdp_out
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.tdp_out:
    leave
    ret
END_FUNC tb_drop_pending

;; ============================================================================
;; tb_write_dec(rdi = signed value) -> nothing
;; ============================================================================
TD_BUF   equ 32
TD_FRAME equ 48             ; + 0 pushes = 48
DEF_FUNC tb_write_dec, TD_FRAME
    mov rax, rdi
    lea rcx, [rbp - TD_BUF]
    add rcx, 24                     ; one past the digit area
    mov r8, rcx
    xor r9d, r9d
    test rax, rax
    jns .td_pos
    mov r9d, 1
    neg rax
.td_pos:
    mov r10d, 10
.td_loop:
    xor edx, edx
    div r10
    add dl, '0'
    dec rcx
    mov [rcx], dl
    test rax, rax
    jnz .td_loop
    test r9d, r9d
    jz .td_out
    dec rcx
    mov byte [rcx], '-'
.td_out:
    mov rdi, rcx
    mov rsi, r8
    sub rsi, rcx
    call tb_write
    leave
    ret
END_FUNC tb_write_dec

;; ============================================================================
;; tb_write_carets(rdi = the raw source line, rsi = its length in bytes,
;;                 rdx = how many leading whitespace bytes were stripped,
;;                 rcx = the four-qword location) -> nothing
;;
;; CPython's tb_displayline, in the same order:
;;
;;   * the columns are byte offsets into the line and the carets are drawn in
;;     characters, so both ends are converted first;
;;   * on one line, the segment between them decides whether there are inner
;;     anchors -- `~~^~~` rather than `^^^^^`;
;;   * across lines, the highlight runs to the last non-whitespace character;
;;   * and when the primary run covers the whole stripped line and there are
;;     no inner anchors, the row is left out entirely, because underlining a
;;     line with itself says nothing.
;;
;; The row starts at the stripped indentation minus four, which is what puts
;; the first caret under the right column of a line printed with a four-space
;; indent.  It is arithmetic on signed offsets: with no indentation at all
;; the counter starts at -4.
;; ============================================================================
TC_LINE  equ 8
TC_LEN   equ 16
TC_I     equ 24
TC_LOC   equ 32
TC_ANCH  equ 48             ; two qwords
TC_START equ 56
TC_END   equ 64
TC_LEFT  equ 72
TC_RIGHT equ 80
TC_PRIM  equ 88
TC_SEC   equ 96
TC_SEGB  equ 104            ; the segment's start, as a clamped byte offset
TC_BUF   equ 112 + TB_LINE
TC_FRAME equ TC_BUF + 16    ; + 2 pushes = TC_BUF + 32

DEF_FUNC_LOCAL tb_write_carets, TC_FRAME
    push rbx
    push r12
    mov [rbp - TC_LINE], rdi
    mov [rbp - TC_LEN], rsi
    mov [rbp - TC_I], rdx
    mov [rbp - TC_LOC], rcx
    mov byte [rbp - TC_PRIM], '^'
    mov byte [rbp - TC_SEC], '^'
    mov qword [rbp - TC_LEFT], -1
    mov qword [rbp - TC_RIGHT], -1

    ; No location, or no columns: CPython prints the line and no carets.
    cmp qword [rcx], 0
    jl .tc_out
    mov rax, [rcx + 16]
    test rax, rax
    jl .tc_out
    mov rdx, [rcx + 24]
    test rdx, rdx
    jl .tc_out
    ; Clamp rather than give up: the end column of an expression that runs
    ; past this line is a column on a LATER line, and the multi-line branch
    ; below replaces it anyway.
    cmp rax, rsi
    jbe .tc_start_ok
    mov rax, rsi
.tc_start_ok:
    cmp rdx, rsi
    jbe .tc_end_ok
    mov rdx, rsi
.tc_end_ok:

    ; Byte offsets to character offsets.
    mov rdi, [rbp - TC_LINE]
    mov rsi, rax
    push rdx
    call tb_byte_to_char
    pop rdx
    mov [rbp - TC_START], rax
    mov rdi, [rbp - TC_LINE]
    mov rsi, rdx
    call tb_byte_to_char
    mov [rbp - TC_END], rax

    mov rcx, [rbp - TC_LOC]
    mov rax, [rcx]
    cmp rax, [rcx + 8]
    jne .tc_multiline

    ; One line: ask the segment whether it has inner anchors.  The columns are
    ; clamped to the line, so a truncated line cannot walk off the buffer.
    mov rdi, [rbp - TC_LINE]
    mov rax, [rcx + 16]
    cmp rax, [rbp - TC_LEN]
    jbe .tc_seg_start_ok
    mov rax, [rbp - TC_LEN]
.tc_seg_start_ok:
    mov [rbp - TC_SEGB], rax
    add rdi, rax
    mov rsi, [rcx + 24]
    cmp rsi, [rbp - TC_LEN]
    jbe .tc_seg_end_ok
    mov rsi, [rbp - TC_LEN]
.tc_seg_end_ok:
    sub rsi, rax
    jle .tc_measure
    lea rdx, [rbp - TC_ANCH]
    call tb_anchors
    test eax, eax
    jz .tc_measure
    ; The anchors are byte offsets within the segment; CPython converts them
    ; the same way and adds the segment's own start.
    mov rdi, [rbp - TC_LINE]
    add rdi, [rbp - TC_SEGB]
    mov rsi, [rbp - TC_ANCH]
    call tb_byte_to_char
    add rax, [rbp - TC_START]
    mov [rbp - TC_LEFT], rax
    mov rdi, [rbp - TC_LINE]
    add rdi, [rbp - TC_SEGB]
    mov rsi, [rbp - TC_ANCH + 8]
    call tb_byte_to_char
    add rax, [rbp - TC_START]
    mov [rbp - TC_RIGHT], rax
    mov byte [rbp - TC_PRIM], '~'
    mov byte [rbp - TC_SEC], '^'
    jmp .tc_measure

.tc_multiline:
    ; The expression runs past this line: highlight to its last
    ; non-whitespace character.
    mov rdx, [rbp - TC_LEN]
.tc_ml_scan:
    test rdx, rdx
    jz .tc_ml_done
    mov rax, [rbp - TC_LINE]
    movzx ecx, byte [rax + rdx - 1]
    cmp cl, ' '
    je .tc_ml_next
    cmp cl, 9
    je .tc_ml_next
    cmp cl, 12
    je .tc_ml_next
    cmp cl, 13
    je .tc_ml_next
    cmp cl, 10
    jne .tc_ml_done
.tc_ml_next:
    dec rdx
    jmp .tc_ml_scan
.tc_ml_done:
    mov rdi, [rbp - TC_LINE]
    mov rsi, rdx
    call tb_byte_to_char
    mov [rbp - TC_END], rax

.tc_measure:
    ; Elide the row when the primary run is the whole stripped line.
    mov rax, [rbp - TC_LEFT]
    test rax, rax
    jge .tc_emit
    cmp qword [rbp - TC_RIGHT], 0
    jge .tc_emit
    mov rdi, [rbp - TC_LINE]
    mov rsi, [rbp - TC_LEN]
    call tb_byte_to_char        ; the line's length in characters
    sub rax, [rbp - TC_I]       ; the stripped length; the indent is ASCII
    mov rcx, [rbp - TC_END]
    sub rcx, [rbp - TC_START]
    cmp rcx, rax
    je .tc_out

.tc_emit:
    ; Every offset becomes a display column: an East Asian wide or fullwidth
    ; character takes two (_PyPegen_calculate_display_width).  The elision
    ; test above is in characters, as CPython's is; the indentation is ASCII,
    ; so the counter's start is the same in either.
    mov rdx, [rbp - TC_START]
    call tc_display
    mov [rbp - TC_START], rax
    mov rdx, [rbp - TC_END]
    call tc_display
    mov [rbp - TC_END], rax
    mov rdx, [rbp - TC_LEFT]
    test rdx, rdx
    js .tc_dp_done
    call tc_display
    mov [rbp - TC_LEFT], rax
    mov rdx, [rbp - TC_RIGHT]
    call tc_display
    mov [rbp - TC_RIGHT], rax
.tc_dp_done:
    ; offset = i - 4, then one character per ++offset up to end.
    mov rbx, [rbp - TC_I]
    sub rbx, 4                  ; the counter, signed
    xor r12, r12                ; bytes in the buffer
.tc_loop:
    inc rbx
    cmp rbx, [rbp - TC_END]
    jg .tc_flush
    cmp r12, TB_LINE - 1
    jae .tc_flush
    mov al, ' '
    cmp rbx, [rbp - TC_START]
    jle .tc_put
    mov al, [rbp - TC_PRIM]
    cmp qword [rbp - TC_LEFT], 0
    jl .tc_put
    cmp rbx, [rbp - TC_LEFT]
    jle .tc_put
    cmp rbx, [rbp - TC_RIGHT]
    jg .tc_put
    mov al, [rbp - TC_SEC]
.tc_put:
    lea rcx, [rbp - TC_BUF]
    mov [rcx + r12], al
    inc r12
    jmp .tc_loop

.tc_flush:
    ; The row is written even when no column falls in it -- an indented
    ; frame's first line has a zero-width location -- as an empty line, the
    ; way print_error_location_carets ends every row it starts.
    test r12, r12
    jz .tc_row_end
    lea rdi, [rbp - TC_BUF]
    mov rsi, r12
    call tb_write
.tc_row_end:
    CSTRING rdi, `\n`
    call tb_write_cstr
.tc_out:
    pop r12
    pop rbx
    leave
    ret

;; tc_display(rdx = a character offset into [rbp - TC_LINE]) -> rax = its
;; display column.  A local subroutine on tb_write_carets's frame.
tc_display:
    sub rsp, 8
    mov rdi, [rbp - TC_LINE]
    mov rsi, [rbp - TC_LEN]
    call tb_display_width
    add rsp, 8
    ret
END_FUNC tb_write_carets

;; ============================================================================
;; tb_display_width(rdi = a UTF-8 line, rsi = its length in bytes, rdx = a
;; character offset) -> rax = the terminal columns those characters take
;;
;; _PyPegen_calculate_display_width: ASCII counts one, and any other
;; character two when unicodedata.east_asian_width calls it W or F, else one.
;; A malformed byte counts as one narrow character, and the walk never reads
;; past the line.
;; ============================================================================
TDW_FRAME equ 8             ; + 5 pushes = 48, 16-aligned
extern ud_eaw_wide
DEF_FUNC tb_display_width, TDW_FRAME
    push rbx                    ; byte index
    push r12                    ; the line
    push r13                    ; its length
    push r14                    ; characters still to measure
    push r15                    ; columns so far
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    xor ebx, ebx
    xor r15d, r15d
.tdw_loop:
    test r14, r14
    jle .tdw_done
    cmp rbx, r13
    jae .tdw_done
    dec r14
    movzx eax, byte [r12 + rbx]
    cmp eax, 0x80
    jb .tdw_narrow
    cmp eax, 0xC0
    jb .tdw_narrow              ; a stray continuation byte
    cmp eax, 0xE0
    jb .tdw_two
    cmp eax, 0xF0
    jb .tdw_three
    cmp eax, 0xF8
    jae .tdw_narrow
    lea rcx, [rbx + 4]
    cmp rcx, r13
    ja .tdw_narrow
    and eax, 0x07
    mov ecx, 3
    jmp .tdw_cont
.tdw_three:
    lea rcx, [rbx + 3]
    cmp rcx, r13
    ja .tdw_narrow
    and eax, 0x0F
    mov ecx, 2
    jmp .tdw_cont
.tdw_two:
    lea rcx, [rbx + 2]
    cmp rcx, r13
    ja .tdw_narrow
    and eax, 0x1F
    mov ecx, 1
.tdw_cont:
    ; Fold in ecx continuation bytes.
    inc rbx
.tdw_cont_loop:
    movzx edx, byte [r12 + rbx]
    and edx, 0x3F
    shl eax, 6
    or eax, edx
    inc rbx
    dec ecx
    jnz .tdw_cont_loop
    mov edi, eax
    call ud_eaw_wide
    inc r15
    add r15, rax
    jmp .tdw_loop
.tdw_narrow:
    inc rbx
    inc r15
    jmp .tdw_loop
.tdw_done:
    mov rax, r15
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tb_display_width

;; tb_byte_to_char(rdi = buffer, rsi = a byte offset) -> rax = the character
;; offset, counting UTF-8 lead bytes.  An ASCII line, which is nearly every
;; line, answers rsi.
DEF_FUNC_BARE tb_byte_to_char
    xor eax, eax
    xor ecx, ecx
.b2c_loop:
    cmp rcx, rsi
    jae .b2c_done
    mov dl, [rdi + rcx]
    and dl, 0xC0
    cmp dl, 0x80
    je .b2c_next
    inc rax
.b2c_next:
    inc rcx
    jmp .b2c_loop
.b2c_done:
    ret
END_FUNC tb_byte_to_char

;; ============================================================================
;; tb_anchors(rdi = segment, rsi = length, rdx = out: left, right byte offsets)
;;   -> eax = 1 when the segment is a top-level binary operation or subscript
;;
;; CPython parses the segment with the real parser and looks at the one node
;; it produces: only a BinOp or a Subscript gets the `~~^~~` treatment, and
;; anything else -- a call, a comparison, a boolean operator, a tuple -- gets
;; a plain row of carets.  Running the compiler from inside the unwinder is
;; not an option, so this reads the same answer off a token scan:
;;
;;   * the top-level BinOp's operator is the one of lowest precedence at
;;     bracket depth zero, the last of its kind because they associate left --
;;     except `**`, which associates right, so there the first;
;;   * anything that would make the top node something other than a BinOp --
;;     a comma, a comparison, `and`, `or`, `not`, `if`, `lambda`, a colon --
;;     rules the segment out entirely;
;;   * failing that, a segment ending in `]` whose matching `[` follows an
;;     operand is a subscript.
;;
;; The offsets are bytes within the segment, as CPython's are before it
;; converts them.
;; ============================================================================
AN_OUT   equ 8
AN_PREC  equ 16             ; best (lowest) precedence seen, 99 for none
AN_IDX   equ 24             ; byte offset of that operator
AN_LEN   equ 32             ; its length, 1 or 2
AN_DISQ  equ 40             ; the segment cannot be a BinOp or Subscript
AN_SOPEN equ 48             ; `[` of the last depth-0 subscript, or -1
AN_SCLOSE equ 56            ; its `]`, or -1
AN_FRAME equ 72            ; + 5 pushes = 112, 16-aligned

; Precedence, lowest binding first.  Only the binary operators appear.
AN_P_OR   equ 1
AN_P_XOR  equ 2
AN_P_AND  equ 3
AN_P_SHIFT equ 4
AN_P_ADD  equ 5
AN_P_MUL  equ 6
AN_P_POW  equ 7

DEF_FUNC tb_anchors, AN_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov [rbp - AN_OUT], rdx
    mov qword [rbp - AN_PREC], 99
    mov qword [rbp - AN_IDX], -1
    mov qword [rbp - AN_LEN], 0
    mov qword [rbp - AN_DISQ], 0
    mov qword [rbp - AN_SOPEN], -1
    mov qword [rbp - AN_SCLOSE], -1
    xor r13, r13                    ; i
    xor r14, r14                    ; bracket depth
    xor r15, r15                    ; 1 = the previous token can end an operand

.an_loop:
    cmp r13, r12
    jae .an_end
    movzx eax, byte [rbx + r13]

    cmp al, ' '
    je .an_skip1
    cmp al, 9
    je .an_skip1
    cmp al, 12
    je .an_skip1
    cmp al, 13
    je .an_skip1
    cmp al, 10
    je .an_skip1

    cmp al, '#'
    je .an_end                      ; a comment ends the expression

    cmp al, 39                      ; '
    je .an_string
    cmp al, '"'
    je .an_string

    cmp al, '('
    je .an_open
    cmp al, '['
    je .an_open_sq
    cmp al, '{'
    je .an_open
    cmp al, ')'
    je .an_close
    cmp al, ']'
    je .an_close_sq
    cmp al, '}'
    je .an_close

    ; a name, or a string prefix.  A byte at or above 0x80 is part of a
    ; non-ASCII identifier -- `ä / b` is a division like any other -- and
    ; falling through to .an_operator for it made the whole expression the
    ; caret span rather than anchoring on the operator.
    cmp al, 0x80
    jae .an_name
    cmp al, '_'
    je .an_name
    or al, 0x20
    cmp al, 'a'
    jb .an_maybe_digit
    cmp al, 'z'
    jbe .an_name
.an_maybe_digit:
    movzx eax, byte [rbx + r13]
    cmp al, '0'
    jb .an_operator
    cmp al, '9'
    jbe .an_number
    jmp .an_operator

.an_skip1:
    inc r13
    jmp .an_loop

.an_open:
    inc r14
    inc r13
    xor r15, r15
    jmp .an_loop

.an_open_sq:
    ; A `[` after an operand opens a subscript; after anything else it is a
    ; list display, which is not what the anchor rule is about.
    test r14, r14
    jnz .an_open_sq_deep
    test r15, r15
    jz .an_open_sq_deep
    mov [rbp - AN_SOPEN], r13
.an_open_sq_deep:
    inc r14
    inc r13
    xor r15, r15
    jmp .an_loop

.an_close:
    dec r14
    inc r13
    mov r15d, 1
    jmp .an_loop

.an_close_sq:
    dec r14
    test r14, r14
    jnz .an_close_sq_deep
    cmp qword [rbp - AN_SOPEN], 0
    jl .an_close_sq_deep
    mov [rbp - AN_SCLOSE], r13
.an_close_sq_deep:
    inc r13
    mov r15d, 1
    jmp .an_loop

.an_string:
    ; Skip a string literal, single or triple quoted, honouring backslashes.
    mov cl, al                      ; the quote character
    mov rdx, r13
    inc rdx
    ; triple?
    lea rax, [r13 + 2]
    cmp rax, r12
    jae .an_str_single
    cmp cl, [rbx + r13 + 1]
    jne .an_str_single
    cmp cl, [rbx + r13 + 2]
    jne .an_str_single
    add rdx, 2
.an_str_triple:
    cmp rdx, r12
    jae .an_str_done
    mov al, [rbx + rdx]
    cmp al, 92                      ; backslash
    je .an_str_triple_esc
    cmp al, cl
    jne .an_str_triple_next
    lea rax, [rdx + 2]
    cmp rax, r12
    jae .an_str_triple_next
    cmp cl, [rbx + rdx + 1]
    jne .an_str_triple_next
    cmp cl, [rbx + rdx + 2]
    jne .an_str_triple_next
    add rdx, 3
    jmp .an_str_done
.an_str_triple_esc:
    inc rdx
.an_str_triple_next:
    inc rdx
    jmp .an_str_triple

.an_str_single:
    cmp rdx, r12
    jae .an_str_done
    mov al, [rbx + rdx]
    cmp al, 92
    je .an_str_single_esc
    cmp al, cl
    je .an_str_single_close
    cmp al, 10
    je .an_str_done
    inc rdx
    jmp .an_str_single
.an_str_single_esc:
    add rdx, 2
    jmp .an_str_single
.an_str_single_close:
    inc rdx
.an_str_done:
    mov r13, rdx
    mov r15d, 1
    jmp .an_loop

.an_name:
    ; Read the identifier, then decide whether it is a keyword that rules the
    ; segment out, or a string prefix, or an ordinary name.
    mov rdx, r13
.an_name_scan:
    cmp rdx, r12
    jae .an_name_done
    movzx eax, byte [rbx + rdx]
    cmp al, 0x80
    jae .an_name_next           ; a continuation or lead byte of a non-ASCII
                                ; identifier; stopping here left the cursor
                                ; where it was and the scan spun forever
    cmp al, '_'
    je .an_name_next
    cmp al, '0'
    jb .an_name_done
    cmp al, '9'
    jbe .an_name_next
    or al, 0x20
    cmp al, 'a'
    jb .an_name_done
    cmp al, 'z'
    ja .an_name_done
.an_name_next:
    inc rdx
    jmp .an_name_scan
.an_name_done:
    ; A prefix immediately followed by a quote is a string, not a name.
    cmp rdx, r12
    jae .an_name_plain
    movzx eax, byte [rbx + rdx]
    cmp al, 39
    je .an_name_string
    cmp al, '"'
    jne .an_name_plain
.an_name_string:
    mov r13, rdx
    movzx eax, byte [rbx + r13]
    jmp .an_string
.an_name_plain:
    test r14, r14
    jnz .an_name_ordinary          ; inside brackets nothing disqualifies
    mov rdi, rbx
    add rdi, r13
    mov rsi, rdx
    sub rsi, r13
    push rdx
    call tb_anchor_keyword
    pop rdx
    test eax, eax
    jz .an_name_ordinary
    mov qword [rbp - AN_DISQ], 1
    mov r13, rdx
    xor r15, r15
    jmp .an_loop
.an_name_ordinary:
    mov r13, rdx
    mov r15d, 1
    jmp .an_loop

.an_number:
    ; Digits, letters, dots and underscores, with the sign of an exponent.
    mov rdx, r13
.an_num_scan:
    cmp rdx, r12
    jae .an_num_done
    movzx eax, byte [rbx + rdx]
    cmp al, '.'
    je .an_num_next
    cmp al, '_'
    je .an_num_next
    cmp al, '0'
    jb .an_num_done
    cmp al, '9'
    jbe .an_num_next
    or al, 0x20
    cmp al, 'a'
    jb .an_num_done
    cmp al, 'z'
    ja .an_num_done
    ; an exponent takes the sign that follows it
    cmp al, 'e'
    jne .an_num_next
    lea rcx, [rdx + 1]
    cmp rcx, r12
    jae .an_num_next
    movzx eax, byte [rbx + rcx]
    cmp al, '+'
    je .an_num_exp
    cmp al, '-'
    jne .an_num_next
.an_num_exp:
    inc rdx
.an_num_next:
    inc rdx
    jmp .an_num_scan
.an_num_done:
    mov r13, rdx
    mov r15d, 1
    jmp .an_loop

.an_operator:
    movzx eax, byte [rbx + r13]
    movzx ecx, byte [rbx + r13 + 1]        ; one past is the NUL or the next
    lea rdx, [r13 + 1]
    cmp rdx, r12
    jb .an_op_have_next
    xor ecx, ecx
.an_op_have_next:

    cmp al, '.'
    je .an_op_dot
    cmp al, ','
    je .an_op_disq
    cmp al, ':'
    je .an_op_disq
    cmp al, ';'
    je .an_op_disq
    cmp al, '='
    je .an_op_disq
    cmp al, '!'
    je .an_op_disq
    cmp al, '~'
    je .an_op_unary

    cmp al, '<'
    je .an_op_lt
    cmp al, '>'
    je .an_op_gt

    ; The rest are binary only in operand position; in any other position a
    ; `+`, `-` or `*` is a unary or a star, and neither is an anchor.
    test r15, r15
    jz .an_op_unary

    cmp al, '|'
    je .an_op_or
    cmp al, '^'
    je .an_op_xor
    cmp al, '&'
    je .an_op_and
    cmp al, '+'
    je .an_op_add
    cmp al, '-'
    je .an_op_add
    cmp al, '@'
    je .an_op_mul1
    cmp al, '%'
    je .an_op_mul1
    cmp al, '/'
    je .an_op_slash
    cmp al, '*'
    je .an_op_star
    jmp .an_op_unary                       ; something else: ignore it

.an_op_dot:
    inc r13
    xor r15, r15
    jmp .an_loop

.an_op_unary:
    inc r13
    xor r15, r15
    jmp .an_loop

.an_op_disq:
    test r14, r14
    jnz .an_op_unary
    mov qword [rbp - AN_DISQ], 1
    jmp .an_op_unary

.an_op_lt:
    cmp cl, '<'
    jne .an_op_disq
    mov esi, AN_P_SHIFT
    mov edi, 2
    jmp .an_op_record
.an_op_gt:
    cmp cl, '>'
    jne .an_op_disq
    mov esi, AN_P_SHIFT
    mov edi, 2
    jmp .an_op_record
.an_op_or:
    mov esi, AN_P_OR
    mov edi, 1
    jmp .an_op_record
.an_op_xor:
    mov esi, AN_P_XOR
    mov edi, 1
    jmp .an_op_record
.an_op_and:
    mov esi, AN_P_AND
    mov edi, 1
    jmp .an_op_record
.an_op_add:
    mov esi, AN_P_ADD
    mov edi, 1
    jmp .an_op_record
.an_op_mul1:
    mov esi, AN_P_MUL
    mov edi, 1
    jmp .an_op_record
.an_op_slash:
    mov esi, AN_P_MUL
    mov edi, 1
    cmp cl, '/'
    jne .an_op_record
    mov edi, 2
    jmp .an_op_record
.an_op_star:
    cmp cl, '*'
    je .an_op_pow
    mov esi, AN_P_MUL
    mov edi, 1
    jmp .an_op_record
.an_op_pow:
    mov esi, AN_P_POW
    mov edi, 2

.an_op_record:
    ; esi = precedence, edi = operator length
    test r14, r14
    jnz .an_op_recorded            ; only depth zero is the top level
    movsxd rax, esi
    cmp rax, [rbp - AN_PREC]
    jb .an_op_take
    jne .an_op_recorded
    ; Equal precedence: the later one is the top node, because everything
    ; here associates left -- except `**`, where the first one is.
    cmp esi, AN_P_POW
    je .an_op_recorded
.an_op_take:
    mov [rbp - AN_PREC], rax
    mov [rbp - AN_IDX], r13
    movsxd rax, edi
    mov [rbp - AN_LEN], rax
.an_op_recorded:
    movsxd rax, edi
    add r13, rax
    xor r15, r15
    jmp .an_loop

.an_end:
    cmp qword [rbp - AN_DISQ], 0
    jne .an_no
    mov rax, [rbp - AN_IDX]
    test rax, rax
    jl .an_try_subscript
    mov rdx, [rbp - AN_OUT]
    mov [rdx], rax
    add rax, [rbp - AN_LEN]
    mov [rdx + 8], rax
    mov eax, 1
    jmp .an_out

.an_try_subscript:
    ; The segment is a subscript when its last character closes one.
    mov rax, [rbp - AN_SCLOSE]
    test rax, rax
    jl .an_no
    lea rcx, [rax + 1]
    cmp rcx, r12
    jne .an_no
    mov rdx, [rbp - AN_SOPEN]
    test rdx, rdx
    jle .an_no                     ; `[1, 2]` is a list, not a subscript
    mov r8, [rbp - AN_OUT]
    mov [r8], rdx
    mov [r8 + 8], rcx
    mov eax, 1
    jmp .an_out

.an_no:
    xor eax, eax
.an_out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tb_anchors

;; tb_anchor_keyword(rdi = name, rsi = length) -> eax = 1 when the name makes
;; the segment something other than a BinOp or a Subscript.
DEF_FUNC_LOCAL tb_anchor_keyword
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    lea rcx, [rel tb_anchor_keywords]
.ak_loop:
    mov rdx, [rcx]
    test rdx, rdx
    jz .ak_no
    ; compare rsi bytes and require the table entry to end there
    xor eax, eax
.ak_cmp:
    cmp rax, r12
    jge .ak_cmp_end
    mov r8b, [rdx + rax]
    test r8b, r8b
    jz .ak_next
    cmp r8b, [rbx + rax]
    jne .ak_next
    inc rax
    jmp .ak_cmp
.ak_cmp_end:
    cmp byte [rdx + rax], 0
    je .ak_yes
.ak_next:
    add rcx, 8
    jmp .ak_loop
.ak_yes:
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret
.ak_no:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC tb_anchor_keyword

section .rodata
tsr_utf8: db "utf-8"
tb_kw_if:     db "if", 0
tb_kw_else:   db "else", 0
tb_kw_or:     db "or", 0
tb_kw_and:    db "and", 0
tb_kw_not:    db "not", 0
tb_kw_in:     db "in", 0
tb_kw_is:     db "is", 0
tb_kw_lambda: db "lambda", 0
tb_kw_for:    db "for", 0
tb_kw_yield:  db "yield", 0
align 8
tb_anchor_keywords:
    dq tb_kw_if, tb_kw_else, tb_kw_or, tb_kw_and, tb_kw_not
    dq tb_kw_in, tb_kw_is, tb_kw_lambda, tb_kw_for, tb_kw_yield
    dq 0
section .text

;; ============================================================================
;; tb_write_source(rdi = filename str, rsi = line number, rdx = code object or
;;                 0, rcx = lasti in code units) -> nothing
;; Prints the source line stripped and indented four spaces, and under it the
;; caret line, when the code object's location table says which part of the
;; line the failing instruction came from.  A file that cannot be opened
;; simply produces nothing, which is what CPython does.  The file is scanned
;; in chunks, so a large source costs no extra memory and the frame stays
;; small enough to use while unwinding.
;; ============================================================================
TS_FD    equ 8
TS_TGT   equ 16
TS_CUR   equ 24
TS_LEN   equ 32
TS_CODE  equ 40
TS_LASTI equ 48
TS_LOC   equ 88             ; four qwords: start line, end line, start, end col
TS_PATH  equ 96 + TB_PATH
TS_LBUF  equ TS_PATH + TB_LINE
TS_CBUF  equ TS_LBUF + TB_CHUNK
TS_FRAME equ TS_CBUF + 16
DEF_FUNC tb_write_source, TS_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - TS_TGT], rsi
    mov [rbp - TS_CODE], rdx
    mov [rbp - TS_LASTI], rcx
    mov qword [rbp - TS_CUR], 1
    mov qword [rbp - TS_LEN], 0
    mov qword [rbp - TS_FD], -1

    test rsi, rsi
    jle .ts_out
    test rdi, rdi
    jz .ts_out
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    jne .ts_out
    mov rdx, [rdi + PyStrObject.ob_size]
    cmp rdx, TB_PATH - 1
    jae .ts_out

    ; Copy the filename into a NUL-terminated buffer for open(2)
    lea rcx, [rbp - TS_PATH]
    lea rsi, [rdi + PyStrObject.data]
    xor eax, eax
.ts_copy:
    cmp rax, rdx
    jge .ts_copied
    mov r8b, [rsi + rax]
    mov [rcx + rax], r8b
    inc rax
    jmp .ts_copy
.ts_copied:
    mov byte [rcx + rax], 0

    lea rdi, [rbp - TS_PATH]
    xor esi, esi                    ; O_RDONLY
    xor edx, edx
    call sys_open
    test eax, eax
    js .ts_out
    movsx rax, eax
    mov [rbp - TS_FD], rax

.ts_read:
    mov rdi, [rbp - TS_FD]
    lea rsi, [rbp - TS_CBUF]
    mov edx, TB_CHUNK
    call sys_read
    test rax, rax
    jle .ts_flush
    mov r12, rax                    ; bytes read
    xor rbx, rbx                    ; index
.ts_scan:
    cmp rbx, r12
    jge .ts_read
    lea rax, [rbp - TS_CBUF]
    movzx r13d, byte [rax + rbx]
    inc rbx
    cmp r13b, 10
    je .ts_newline
    mov rax, [rbp - TS_CUR]
    cmp rax, [rbp - TS_TGT]
    jne .ts_scan
    mov rax, [rbp - TS_LEN]
    cmp rax, TB_LINE - 1
    jae .ts_scan
    lea rcx, [rbp - TS_LBUF]
    mov [rcx + rax], r13b
    inc rax
    mov [rbp - TS_LEN], rax
    jmp .ts_scan
.ts_newline:
    mov rax, [rbp - TS_CUR]
    cmp rax, [rbp - TS_TGT]
    je .ts_flush
    inc rax
    mov [rbp - TS_CUR], rax
    jmp .ts_scan

.ts_flush:
    mov rax, [rbp - TS_CUR]
    cmp rax, [rbp - TS_TGT]
    jne .ts_close
    cmp qword [rbp - TS_LEN], 0
    je .ts_close
    ; A file with a coding cookie is decoded with it, and the line goes on
    ; as UTF-8 -- the encoding the location table's columns count in.
    mov rdi, [rbp - TS_FD]
    lea rsi, [rbp - TS_LBUF]
    lea rdx, [rbp - TS_LEN]
    lea rcx, [rbp - TS_CBUF]
    call tb_source_recode
    mov rdx, [rbp - TS_LEN]
    test rdx, rdx
    jz .ts_close
    ; Strip leading whitespace, then trailing.
    xor rcx, rcx
.ts_lstrip:
    cmp rcx, rdx
    jge .ts_close
    lea rax, [rbp - TS_LBUF]
    mov r8b, [rax + rcx]
    cmp r8b, ' '
    je .ts_lnext
    cmp r8b, 9
    je .ts_lnext
    cmp r8b, 13
    je .ts_lnext
    jmp .ts_lstripped
.ts_lnext:
    inc rcx
    jmp .ts_lstrip
.ts_lstripped:
.ts_rstrip:
    cmp rdx, rcx
    jle .ts_close
    lea rax, [rbp - TS_LBUF]
    mov r8b, [rax + rdx - 1]
    cmp r8b, ' '
    je .ts_rnext
    cmp r8b, 9
    je .ts_rnext
    cmp r8b, 13
    je .ts_rnext
    jmp .ts_emit
.ts_rnext:
    dec rdx
    jmp .ts_rstrip
.ts_emit:
    push rcx
    push rdx
    CSTRING rdi, "    "
    call tb_write_cstr
    pop rdx
    pop rcx
    push rcx
    lea rdi, [rbp - TS_LBUF]
    add rdi, rcx
    mov rsi, rdx
    sub rsi, rcx
    call tb_write
    CSTRING rdi, `\n`
    call tb_write_cstr
    pop rcx

    ; The caret line under it, when there is a location to draw from.
    cmp qword [rbp - TS_CODE], 0
    je .ts_close
    cmp qword [rbp - TS_LASTI], 0
    jl .ts_close
    push rcx
    mov rdi, [rbp - TS_CODE]
    mov rsi, [rbp - TS_LASTI]
    lea rdx, [rbp - TS_LOC]
    call code_addr2location
    pop rcx
    test eax, eax
    jz .ts_close
    lea rdi, [rbp - TS_LBUF]
    mov rsi, [rbp - TS_LEN]
    mov rdx, rcx                    ; the leading whitespace we stripped
    lea rcx, [rbp - TS_LOC]
    call tb_write_carets

.ts_close:
    mov rdi, [rbp - TS_FD]
    test rdi, rdi
    jl .ts_out
    call sys_close
.ts_out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tb_write_source

;; ============================================================================
;; tb_source_recode(rdi = the source file's fd, rsi = the line's bytes, a
;;                  TB_LINE buffer, rdx = pointer to their count, rcx = a
;;                  TB_CHUNK scratch buffer) -> nothing; the line is rewritten
;;                  in UTF-8, or its count set to 0 if it cannot be decoded
;;
;; CPython reads the line through a TextIOWrapper opened with the encoding
;; the tokenizer finds (_PyTokenizer_FindEncodingFilename): a "coding[:=]name"
;; in a comment that is the whole of line 1, or of line 2 when line 1 is
;; nothing but a comment or blanks (get_coding_spec, check_coding_spec).  No
;; cookie, or one that names UTF-8, leaves the line as it is.  Any other is
;; decoded with bytes.decode, so every codec the interpreter has is honoured;
;; a line that does not decode is not printed, as CPython prints none when
;; its read fails.
;; ============================================================================
TSR_FD    equ 8
TSR_LINE  equ 16
TSR_LENP  equ 24
TSR_BUF   equ 32
TSR_N     equ 40            ; bytes of the file's head in the scratch
TSR_ENC   equ 48            ; the encoding name, a pointer into the scratch
TSR_ELEN  equ 56
TSR_ARGS  equ 72            ; two Values: the line as bytes, the encoding
TSR_FRAME equ 80            ; + 0 pushes = 80, 16-aligned
extern sys_lseek
extern bytes_from_data
extern str_new_heap
extern _bytes_decode_impl
DEF_FUNC tb_source_recode, TSR_FRAME
    mov [rbp - TSR_FD], rdi
    mov [rbp - TSR_LINE], rsi
    mov [rbp - TSR_LENP], rdx
    mov [rbp - TSR_BUF], rcx
    xor esi, esi
    xor edx, edx                ; SEEK_SET
    call sys_lseek
    test rax, rax
    js .tsr_out
    mov rdi, [rbp - TSR_FD]
    mov rsi, [rbp - TSR_BUF]
    mov edx, TB_CHUNK - 1
    call sys_read
    test rax, rax
    jle .tsr_out
    mov [rbp - TSR_N], rax
    mov rcx, [rbp - TSR_BUF]
    mov byte [rcx + rax], 0

    ; Line 1.
    mov rdi, [rbp - TSR_BUF]
    mov rsi, [rbp - TSR_N]
    call tsr_line_len
    mov r8, rax                 ; its length, newline included
    push r8
    sub rsp, 8
    mov rdi, [rbp - TSR_BUF]
    mov rsi, r8
    call tsr_spec
    add rsp, 8
    pop r8
    test rax, rax
    jnz .tsr_have
    test ecx, ecx
    jnz .tsr_out                ; line 1 had code: no cookie on line 2
    ; Line 2.
    mov rdi, [rbp - TSR_BUF]
    add rdi, r8
    mov rsi, [rbp - TSR_N]
    sub rsi, r8
    jle .tsr_out
    push rdi
    sub rsp, 8
    call tsr_line_len
    add rsp, 8
    pop rdi
    mov rsi, rax
    call tsr_spec
    test rax, rax
    jz .tsr_out
.tsr_have:
    mov [rbp - TSR_ENC], rax
    mov [rbp - TSR_ELEN], rdx

    ; "utf-8" and "utf-8-anything", any case, '_' for '-': nothing to do
    ; (get_normal_name's spelling of UTF-8).
    cmp rdx, 5
    jb .tsr_decode
    xor ecx, ecx
.tsr_norm:
    cmp ecx, 5
    je .tsr_norm_tail
    movzx r8d, byte [rax + rcx]
    cmp r8b, 'A'
    jb .tsr_norm_case
    cmp r8b, 'Z'
    ja .tsr_norm_case
    or r8b, 0x20
.tsr_norm_case:
    cmp r8b, '_'
    jne .tsr_norm_cmp
    mov r8b, '-'
.tsr_norm_cmp:
    lea r9, [rel tsr_utf8]
    cmp r8b, [r9 + rcx]
    jne .tsr_decode
    inc ecx
    jmp .tsr_norm
.tsr_norm_tail:
    cmp rdx, 5
    je .tsr_out
    movzx r8d, byte [rax + 5]
    cmp r8b, '-'
    je .tsr_out
    cmp r8b, '_'
    je .tsr_out

.tsr_decode:
    mov rdi, [rbp - TSR_LINE]
    mov rax, [rbp - TSR_LENP]
    mov rsi, [rax]
    call bytes_from_data
    test rax, rax
    jz .tsr_fail
    mov [rbp - TSR_ARGS], rax
    mov rdi, [rbp - TSR_ENC]
    mov rsi, [rbp - TSR_ELEN]
    call str_new_heap
    test rax, rax
    jz .tsr_fail_bytes
    mov [rbp - TSR_ARGS + 8], rax
    lea rdi, [rbp - TSR_ARGS]
    mov esi, 2
    call _bytes_decode_impl     ; err: 0 means the line is not printed
    mov [rbp - TSR_ENC], rax    ; the decoded line, or 0
    mov rdi, [rbp - TSR_ARGS + 8]
    call obj_decref
    mov rdi, [rbp - TSR_ARGS]
    call obj_decref
    mov rax, [rbp - TSR_ENC]
    test rax, rax
    jz .tsr_fail
    ; Copy its UTF-8 back over the line, as much as the buffer holds.
    mov rdx, [rax + PyStrObject.ob_size]
    cmp rdx, TB_LINE - 1
    jbe .tsr_fits
    mov edx, TB_LINE - 1
.tsr_fits:
    mov rcx, [rbp - TSR_LENP]
    mov [rcx], rdx
    mov rdi, [rbp - TSR_LINE]
    lea rsi, [rax + PyStrObject.data]
    call ap_memcpy
    mov rdi, [rbp - TSR_ENC]
    call obj_decref
    jmp .tsr_out
.tsr_fail_bytes:
    mov rdi, [rbp - TSR_ARGS]
    call obj_decref
.tsr_fail:
    call tb_drop_pending
    mov rcx, [rbp - TSR_LENP]
    mov qword [rcx], 0
.tsr_out:
    leave
    ret

;; tsr_line_len(rdi = text, rsi = bytes available) -> rax = the first line's
;; length, its newline included.  A leaf.
tsr_line_len:
    xor eax, eax
.tll_loop:
    cmp rax, rsi
    jae .tll_out
    cmp byte [rdi + rax], 10
    je .tll_nl
    inc rax
    jmp .tll_loop
.tll_nl:
    inc rax
.tll_out:
    ret

;; tsr_spec(rdi = a line, rsi = its length, newline included) -> rax = the
;; encoding name's first byte, or 0; rdx = its length; ecx = 1 when the line
;; holds something other than a comment and blanks (which ends the search).
;; get_coding_spec and check_coding_spec, byte for byte.  A leaf.
tsr_spec:
    ; Before the '#' only blanks are allowed; anything else is code.
    xor eax, eax
    xor ecx, ecx
    xor r8d, r8d
.ts1_lead:
    cmp r8, rsi
    jae .ts1_none
    movzx edx, byte [rdi + r8]
    cmp dl, '#'
    je .ts1_hash
    cmp dl, 10
    je .ts1_none
    cmp dl, 13
    je .ts1_none
    cmp dl, ' '
    je .ts1_next
    cmp dl, 9
    je .ts1_next
    cmp dl, 12
    je .ts1_next
    mov ecx, 1                  ; code on this line
    jmp .ts1_none
.ts1_next:
    inc r8
    jmp .ts1_lead
.ts1_hash:
    ; "coding" then ':' or '=', at an index below size - 6.
    lea r9, [rsi - 6]
.ts1_scan:
    cmp r8, r9
    jge .ts1_none
    cmp dword [rdi + r8], 'codi'
    jne .ts1_scan_next
    cmp word [rdi + r8 + 4], 'ng'
    jne .ts1_scan_next
    movzx edx, byte [rdi + r8 + 6]
    cmp dl, ':'
    je .ts1_found
    cmp dl, '='
    je .ts1_found
.ts1_scan_next:
    inc r8
    jmp .ts1_scan
.ts1_found:
    lea r10, [r8 + 7]
.ts1_skip:
    movzx edx, byte [rdi + r10]
    cmp dl, ' '
    je .ts1_skip_one
    cmp dl, 9
    jne .ts1_name
.ts1_skip_one:
    inc r10
    jmp .ts1_skip
.ts1_name:
    mov r11, r10
.ts1_name_loop:
    movzx edx, byte [rdi + r11]
    cmp dl, '-'
    je .ts1_name_ok
    cmp dl, '_'
    je .ts1_name_ok
    cmp dl, '.'
    je .ts1_name_ok
    cmp dl, '0'
    jb .ts1_name_end
    cmp dl, '9'
    jbe .ts1_name_ok
    or dl, 0x20
    cmp dl, 'a'
    jb .ts1_name_end
    cmp dl, 'z'
    ja .ts1_name_end
.ts1_name_ok:
    inc r11
    jmp .ts1_name_loop
.ts1_name_end:
    cmp r11, r10
    je .ts1_scan_next           ; "coding:" with no name: keep looking
    lea rax, [rdi + r10]
    mov rdx, r11
    sub rdx, r10
    ret
.ts1_none:
    xor eax, eax
    xor edx, edx
    ret
END_FUNC tb_source_recode

;; ============================================================================
;; tb_print_repeated(rdi = run length) -> nothing -- the elision line CPython prints
;; ============================================================================
DEF_FUNC tb_print_repeated, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    lea rbx, [rdi - TB_RECURSIVE_CUTOFF]
    CSTRING rdi, "  [Previous line repeated "
    call tb_write_cstr
    mov rdi, rbx
    call tb_write_dec
    CSTRING rdi, " more time"
    call tb_write_cstr
    cmp rbx, 1
    je .pr_one
    CSTRING rdi, "s"
    call tb_write_cstr
.pr_one:
    CSTRING rdi, `]\n`
    call tb_write_cstr
    pop rbx
    leave
    ret
END_FUNC tb_print_repeated

;; ============================================================================
;; traceback_print_unraisable(rdi = exception, rsi = the object it came out
;;                            of, or 0)
;;
;; Prints CPython's _PyErr_WriteUnraisableMsg format: a header naming the
;; object, followed by the exception's traceback and message (via
;; PyTraceBack_Print, without walking __cause__/__context__).  Used for
;; exceptions raised in __del__ and dropped-generator cleanups.
;;
;; The object is named by repr, and a repr can itself raise or recurse.  It is
;; called only when it is one of the shapes whose repr is a plain string --
;; the safe answer here is CPython's fallback, "<object repr() failed>".
;; ============================================================================
TPU_EXC   equ 8
TPU_OBJ   equ 16
TPU_MSG   equ 24
TPU_NAME  equ 32
TPU_SINK  equ 40
TPU_PRIOR equ 48
TPU_FRAME equ 48

;; traceback_unraisable_default(rdi = exception, rsi = object) -> void
global traceback_unraisable_default
DEF_FUNC_BARE traceback_unraisable_default
    xor edx, edx
    jmp traceback_unraisable_default_msg
END_FUNC traceback_unraisable_default

;; traceback_unraisable_default_msg(rdi = exception, rsi = object or 0,
;;                                  rdx = message str or 0) -> void
DEF_FUNC traceback_unraisable_default_msg, TPU_FRAME
    mov [rbp - TPU_EXC], rdi
    mov [rbp - TPU_OBJ], rsi
    mov [rbp - TPU_MSG], rdx

    test rdx, rdx
    jnz .message
    CSTRING rdi, "Exception ignored in: "
    call tb_write_cstr
    jmp .name
.message:
    mov rax, [gs:ThreadState.tb_output_sink]
    mov [rbp - TPU_PRIOR], rax
    mov qword [rbp - TPU_SINK], 0
    extern sys_module_obj
    cmp qword [rel sys_module_obj], 0
    je .message_text
    CSTRING rdi, "stderr"
    extern str_from_cstr_heap
    call str_from_cstr_heap
    mov [rbp - TPU_NAME], rax
    mov rdi, [rel sys_module_obj]
    mov rsi, rax
    extern obj_getattr_opt
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov [rbp - TPU_SINK], rax
    mov [gs:ThreadState.tb_output_sink], rax
    mov rdi, [rbp - TPU_NAME]
    call obj_decref
.message_text:
    mov rdi, [rbp - TPU_MSG]
    call tb_write_str
    CSTRING rdi, ":"
    call tb_write_cstr
    mov rax, [rbp - TPU_OBJ]
    test rax, rax
    jz .message_line
    lea rcx, [rel none_singleton]
    cmp rax, rcx
    je .message_line
    CSTRING rdi, " "
    call tb_write_cstr
.name:
    mov rdi, [rbp - TPU_EXC]
    mov rsi, [rbp - TPU_OBJ]
    call tb_unraisable_name
    jmp .print
.message_line:
    CSTRING rdi, `\n`
    call tb_write_cstr
.print:
    mov rdi, [rbp - TPU_EXC]
    mov qword [gs:ThreadState.tb_chain_suppress], 1
    call traceback_print
    mov qword [gs:ThreadState.tb_chain_suppress], 0
    cmp qword [rbp - TPU_MSG], 0
    je .done
    mov rax, [rbp - TPU_PRIOR]
    mov [gs:ThreadState.tb_output_sink], rax
    mov rdi, [rbp - TPU_SINK]
    XDECREF_V rdi, rcx
.done:
    leave
    ret
END_FUNC traceback_unraisable_default_msg

;; tb_unraisable_name(rdi = the exception being reported, rsi = the object to
;; name, or 0) -> nothing -- writes "<repr>\n", or a stand-in when there is no
;; repr to be had.  The exception is only there to be put back: a repr can raise.
TUN_EXC   equ 8
TUN_FRAME equ 16            ; + 0 pushes = 16
DEF_FUNC_LOCAL tb_unraisable_name, TUN_FRAME
    mov [rbp - TUN_EXC], rdi
    mov rdi, rsi
    test rdi, rdi
    jz .tpu_unknown
    extern obj_repr
    call obj_repr               ; err: 0 checked below
    V_TEST_PTR rax, rdx
    ja .tpu_failed
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .tpu_failed_ref
    push rax
    mov rdi, rax
    call tb_write_str
    pop rdi
    call obj_decref
    jmp .tpu_newline

.tpu_failed_ref:
    mov rdi, rax
    call obj_decref
.tpu_failed:
    ; A repr that raised leaves ITS exception pending; the one being reported
    ; is what matters, so put that back.
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .tpu_failed_msg
    mov rax, [rbp - TUN_EXC]
    mov [gs:ThreadState.current_exception], rax
    call obj_decref
.tpu_failed_msg:
    CSTRING rdi, "<object repr() failed>"
    call tb_write_cstr
    jmp .tpu_newline

.tpu_unknown:
    CSTRING rdi, "<unknown>"
    call tb_write_cstr

.tpu_newline:
    CSTRING rdi, `\n`
    call tb_write_cstr
    leave
    ret
END_FUNC tb_unraisable_name

;; ============================================================================
;; traceback_print_unraisable(rdi = exception, rsi = the object it came out of) -> nothing
;;
;; The interpreter's way in.  CPython routes this through sys.unraisablehook,
;; so a program can collect these rather than have them written to stderr --
;; which is also the only way a test can look at one, since the default report
;; names the object by repr and so carries an address.
;;
;; The hook is looked up by name every time, because the point of it is that
;; it can be replaced at any moment.  Anything that goes wrong on the way --
;; no sys module, no hook, a hook that raises -- falls back to printing, and
;; the exception the hook raised is dropped: there is nobody to give it to,
;; which is what made this an unraisable exception in the first place.
;; ============================================================================
TPH_EXC   equ 8
TPH_OBJ   equ 16
TPH_HOOK  equ 24
TPH_ARG   equ 32
TPH_SAVED equ 40
TPH_MSG   equ 48
TPH_ARGV  equ 56            ; one Value
TPH_FRAME equ 72            ; + 1 push = 80, 16-aligned

global traceback_print_unraisable
DEF_FUNC_BARE traceback_print_unraisable
    xor edx, edx
    jmp traceback_print_unraisable_msg
END_FUNC traceback_print_unraisable

;; traceback_print_unraisable_msg(rdi = exception, rsi = object or 0,
;;                                rdx = message str or 0) -> void
DEF_FUNC traceback_print_unraisable_msg, TPH_FRAME
    push rbx
    mov [rbp - TPH_EXC], rdi
    mov [rbp - TPH_OBJ], rsi
    mov [rbp - TPH_MSG], rdx
    mov qword [rbp - TPH_ARG], 0

    ; sys.unraisablehook, if sys is loaded and something replaced it.
    extern sys_module_obj
    mov rbx, [rel sys_module_obj]
    test rbx, rbx
    jz .tph_default
    CSTRING rdi, "unraisablehook"
    extern str_from_cstr_heap
    call str_from_cstr_heap
    push rax
    mov rdi, rbx
    mov rsi, rax
    extern obj_getattr_opt
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov rbx, rax
    pop rdi
    call obj_decref
    test rbx, rbx
    jz .tph_default
    V_TEST_PTR rbx, rax
    ja .tph_default

    ; The default is this printer wearing a builtin's clothes; calling it
    ; would be a detour through a structseq and back.
    mov rax, [rbx + PyObject.ob_type]
    extern builtin_func_type
    lea rcx, [rel builtin_func_type]
    cmp rax, rcx
    jne .tph_call_hook
    extern sys_unraisablehook_func
    mov rax, [rbx + PyBuiltinObject.func_ptr]
    lea rcx, [rel sys_unraisablehook_func]
    cmp rax, rcx
    je .tph_drop_hook

.tph_call_hook:
    mov [rbp - TPH_HOOK], rbx
    ; The five-field structseq CPython passes.
    extern unraisable_args_type
    extern structseq_new
    extern structseq_set
    lea rdi, [rel unraisable_args_type]
    call structseq_new
    test rax, rax
    jz .tph_drop_hook
    mov [rbp - TPH_ARG], rax

    mov rdi, rax
    xor esi, esi
    mov rdx, [rbp - TPH_EXC]
    mov rdx, [rdx + PyObject.ob_type]
    INCREF rdx
    call structseq_set
    mov rdi, [rbp - TPH_ARG]
    mov esi, 1
    mov rdx, [rbp - TPH_EXC]
    INCREF rdx
    call structseq_set
    mov rdi, [rbp - TPH_ARG]
    mov esi, 2
    mov rdx, [rbp - TPH_EXC]
    mov rdx, [rdx + PyExceptionObject.exc_tb]
    test rdx, rdx
    jnz .tph_have_tb
    LOAD_NONE rdx
.tph_have_tb:
    INCREF rdx
    call structseq_set
    mov rdi, [rbp - TPH_ARG]
    mov esi, 3
    mov rdx, [rbp - TPH_MSG]
    test rdx, rdx
    jnz .tph_have_msg
    LOAD_NONE rdx
.tph_have_msg:
    INCREF rdx
    call structseq_set
    mov rdi, [rbp - TPH_ARG]
    mov esi, 4
    mov rdx, [rbp - TPH_OBJ]
    test rdx, rdx
    jnz .tph_have_obj
    LOAD_NONE rdx
.tph_have_obj:
    INCREF rdx
    call structseq_set

    ; The hook runs with no exception pending: it is ordinary Python, and the
    ; one being reported is an argument, not the current state.
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - TPH_SAVED], rax
    mov qword [gs:ThreadState.current_exception], 0

    mov rax, [rbp - TPH_ARG]
    mov [rbp - TPH_ARGV], rax
    mov rdi, [rbp - TPH_HOOK]
    lea rsi, [rbp - TPH_ARGV]
    mov edx, 1
    extern obj_call_n
    call obj_call_n             ; err: a hook that raises is reported below
    push rax
    ; A hook that raises is reported against the HOOK, and the exception it
    ; was given is dropped -- CPython says "Exception ignored in
    ; sys.unraisablehook: <the hook>" and does not fall back to printing the
    ; original.  Reporting both would be reporting the same failure twice.
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .tph_no_exc
    mov qword [gs:ThreadState.current_exception], 0
    push rdi
    CSTRING rdi, "Exception ignored in sys.unraisablehook: "
    call tb_write_cstr
    pop rdi
    push rdi
    mov rsi, [rbp - TPH_HOOK]
    call tb_unraisable_name
    pop rdi
    push rdi
    ; One exception, no chain -- the same rule as the default hook below.
    mov qword [gs:ThreadState.tb_chain_suppress], 1
    call traceback_print
    mov qword [gs:ThreadState.tb_chain_suppress], 0
    pop rdi
    call obj_decref
.tph_no_exc:
    mov rax, [rbp - TPH_SAVED]
    mov [gs:ThreadState.current_exception], rax
    pop rax
    XDECREF_V rax, rdx
.tph_hook_done:
    mov rdi, [rbp - TPH_ARG]
    call obj_decref
    mov rdi, [rbp - TPH_HOOK]
    call obj_decref
    pop rbx
    leave
    ret

.tph_drop_hook:
    mov rdi, rbx
    call obj_decref
.tph_default:
.tph_print:
    mov rdi, [rbp - TPH_EXC]
    mov rsi, [rbp - TPH_OBJ]
    mov rdx, [rbp - TPH_MSG]
    call traceback_unraisable_default_msg
    pop rbx
    leave
    ret
END_FUNC traceback_print_unraisable_msg

;; ============================================================================
;; traceback_print(rdi = exception)
;; Prints the CPython-shaped report for an uncaught exception, on stderr.
;; ============================================================================

;; ============================================================================
;; tb_print_notes(rdi = the exception) -> nothing
;;
;; PEP 678's notes, one per line, immediately after the exception line -- which
;; is where CPython's print_exception_notes puts them.  tb_print_one recurses
;; for the cause and context chain, so a note on a chained exception prints at
;; its own level with nothing further to do.
;;
;; __notes__ is read straight out of the instance dict rather than through
;; exc_getattr.  This runs while an exception is being REPORTED: a getattr walk
;; could reach a class attribute that is not this exception's, and could run
;; Python and raise a second one underneath the first.  For the same reason
;; current_exception is put back exactly as it was -- a note whose str() raises
;; is skipped, not allowed to derail the report it is part of.
;;
;; A list or a tuple is iterated; anything else is printed as its repr, which
;; is what CPython's _safe_string arrives at for the same case.  list and tuple
;; share ob_size at +24 and ob_item at +40, so one loop serves both.
;; ============================================================================
TPN_NOTES equ 8
TPN_IDX   equ 16
TPN_N     equ 24
TPN_TMP   equ 32
TPN_EXC   equ 40            ; current_exception on entry, put back on the way out
TPN_FRAME equ 48            ; + 0 pushes = 48, 16-aligned

extern list_type
extern obj_repr
extern type_is_subtype

DEF_FUNC_LOCAL tb_print_notes, TPN_FRAME
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - TPN_EXC], rax
    mov qword [rbp - TPN_NOTES], 0

    mov rax, [rdi + PyExceptionObject.exc_dict]
    test rax, rax
    jz .tpn_out
    mov [rbp - TPN_TMP], rax
    CSTRING rdi, "__notes__"
    call str_from_cstr_heap
    test rax, rax
    jz .tpn_out
    mov [rbp - TPN_IDX], rax                ; the name, owned, briefly
    mov rdi, [rbp - TPN_TMP]
    mov rsi, rax
    call dict_get           ; err: a failure is dropped at .tpn_miss, once the name is released
    mov [rbp - TPN_NOTES], rax
    mov rdi, [rbp - TPN_IDX]
    call obj_decref

    mov rax, [rbp - TPN_NOTES]
    test rax, rax
    jz .tpn_miss
    V_TEST_PTR rax, rcx
    ja .tpn_repr
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel list_type]
    call type_is_subtype
    test eax, eax
    jnz .tpn_seq
    mov rax, [rbp - TPN_NOTES]
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel tuple_type]
    call type_is_subtype
    test eax, eax
    jz .tpn_repr

.tpn_seq:
    ; A SUBCLASS of either is one, and keeps both offsets -- type_from_parts
    ; puts a subclass's own fields after tp_basicsize.  CPython iterates any
    ; sequence that is not a str or bytes; anything more exotic than these two
    ; takes the repr path here, because asking a Python __getitem__ from
    ; inside an exception report is the one thing this must not do.
    mov rax, [rbp - TPN_NOTES]
    mov rcx, [rax + PyListObject.ob_size]
    mov [rbp - TPN_N], rcx
    mov qword [rbp - TPN_IDX], 0
.tpn_loop:
    mov rcx, [rbp - TPN_IDX]
    cmp rcx, [rbp - TPN_N]
    jge .tpn_out
    mov rax, [rbp - TPN_NOTES]
    mov rax, [rax + PyListObject.ob_item]
    mov rdi, [rax + rcx*8]
    call obj_str                ; err: 0 checked below
    test rax, rax
    jz .tpn_next                            ; str() raised; skip this note
    mov [rbp - TPN_TMP], rax
    mov rdi, rax
    call tb_write_str
    mov rdi, [rbp - TPN_TMP]
    call obj_decref
    CSTRING rdi, `\n`
    call tb_write_cstr
.tpn_next:
    inc qword [rbp - TPN_IDX]
    jmp .tpn_loop

.tpn_repr:
    mov rdi, [rbp - TPN_NOTES]
    call obj_repr               ; err: 0 checked below
    test rax, rax
    jz .tpn_out
    mov [rbp - TPN_TMP], rax
    mov rdi, rax
    call tb_write_str
    mov rdi, [rbp - TPN_TMP]
    call obj_decref
    CSTRING rdi, `\n`
    call tb_write_cstr

.tpn_miss:
    ; No notes -- or the exception's dict could not be searched, and a report
    ; prints what it can.  The exception being reported is still the pending
    ; one here, so only something NEW is dropped: .tpn_out is about to write
    ; the old one back over it.
    mov rdi, [gs:ThreadState.current_exception]
    cmp rdi, [rbp - TPN_EXC]
    je .tpn_out
    test rdi, rdi
    jz .tpn_out
    call obj_decref
.tpn_out:
    mov rdi, [rbp - TPN_NOTES]
    XDECREF_V rdi, rcx
    mov rax, [rbp - TPN_EXC]
    mov [gs:ThreadState.current_exception], rax
    leave
    ret
END_FUNC tb_print_notes

TP_EXC   equ 8
TP_TB    equ 16
TP_TMP   equ 24
TP_LASTC equ 32          ; code object of the previous entry
TP_LASTL equ 40          ; line number of the previous entry
TP_CNT   equ 48          ; length of the current run of identical entries
TP_MSG   equ 56          ; a syntax error's msg, printed in place of str(exc)
TP_FRAME equ 72            ; + 1 push = 80, 16-aligned
TB_RECURSIVE_CUTOFF equ 3
;; traceback_print(rdi = exception) -> nothing
TPR_EXC   equ 8
TPR_SAVED equ 16
DEF_FUNC traceback_print, 16
    ; The report runs Python -- the exception's own __str__, a file's write --
    ; and what is being reported is usually still the exception in flight.
    ; It is taken out of the global for the duration, as everything that runs
    ; Python under a pending exception does (exc_fetch, src/eval.asm); callers
    ; that go on to release current_exception find it where they left it.
    mov [rbp - TPR_EXC], rdi
    extern exc_fetch
    extern exc_restore
    call exc_fetch
    mov [rbp - TPR_SAVED], rax
    mov qword [gs:ThreadState.tb_seen_n], 0
    mov rsi, [rbp - TPR_EXC]
    xor edi, edi
    call tb_print_one
    mov rdi, [rbp - TPR_SAVED]
    call exc_restore
    leave
    ret
END_FUNC traceback_print

;; ============================================================================
;; tb_print_one(rsi = exception) -> eax = 1 if printed, 0 if NULL or cycle
;; The body of traceback_print; tb_seen guards against a cycle in the
;; __cause__ / __context__ chain, which `raise e from e` otherwise turns
;; into unbounded recursion.
;; ============================================================================
DEF_FUNC tb_print_one, TP_FRAME
    push rbx
    mov rdi, rsi
    test rdi, rdi
    jz .tp_out
    mov [rbp - TP_EXC], rdi

    ; Already reported? then this is a cycle; stop here.
    mov rcx, [gs:ThreadState.tb_seen_n]
    xor edx, edx
.tp_seen_scan:
    cmp rdx, rcx
    jge .tp_seen_add
    cmp [gs:ThreadState.tb_seen + rdx*8], rdi
    je .tp_skip
    inc rdx
    jmp .tp_seen_scan
.tp_seen_add:
    cmp rcx, TB_SEEN_MAX
    jae .tp_seen_done
    mov [gs:ThreadState.tb_seen + rcx*8], rdi
    inc rcx
    mov [gs:ThreadState.tb_seen_n], rcx
.tp_seen_done:

    ; The unraisable hook reports one exception, not a chain -- see the flag.
    cmp qword [gs:ThreadState.tb_chain_suppress], 0
    jne .tp_header

    ; A __cause__ or __context__ is reported first, then the linking sentence.
    mov rax, [rdi + PyExceptionObject.exc_cause]
    test rax, rax
    jnz .tp_cause
    ; `raise X from ...` suppresses the implicit context.
    cmp qword [rdi + PyExceptionObject.exc_suppress], 0
    jne .tp_header
    mov rax, [rdi + PyExceptionObject.exc_context]
    test rax, rax
    jz .tp_header
    mov rsi, rax
    call tb_print_one
    test eax, eax
    jz .tp_header
    CSTRING rdi, `\nDuring handling of the above exception, another exception occurred:\n\n`
    call tb_write_cstr
    jmp .tp_header
.tp_cause:
    mov rsi, rax
    call tb_print_one
    test eax, eax
    jz .tp_header
    CSTRING rdi, `\nThe above exception was the direct cause of the following exception:\n\n`
    call tb_write_cstr

.tp_header:
    mov rdi, [rbp - TP_EXC]
    mov rax, [rdi + PyExceptionObject.exc_tb]
    test rax, rax
    jz .tp_body
    mov [rbp - TP_TB], rax
    mov qword [rbp - TP_LASTC], 0
    mov qword [rbp - TP_LASTL], -1
    mov qword [rbp - TP_CNT], 0
    CSTRING rdi, `Traceback (most recent call last):\n`
    call tb_write_cstr

.tp_frame:
    mov rbx, [rbp - TP_TB]
    test rbx, rbx
    jz .tp_tail_repeat

    ; Collapse a run of identical frames the way CPython does: print the
    ; first three, then "[Previous line repeated N more times]".  Without it
    ; a RecursionError printed a thousand copies of one line.
    mov rax, [rbx + PyTracebackObject.tb_code]
    cmp rax, [rbp - TP_LASTC]
    jne .tp_newrun
    mov rax, [rbx + PyTracebackObject.tb_lineno]
    cmp rax, [rbp - TP_LASTL]
    je .tp_samerun
.tp_newrun:
    mov rdi, [rbp - TP_CNT]
    cmp rdi, TB_RECURSIVE_CUTOFF
    jle .tp_run_reset
    push rbx
    call tb_print_repeated
    pop rbx
.tp_run_reset:
    mov rax, [rbx + PyTracebackObject.tb_code]
    mov [rbp - TP_LASTC], rax
    mov rax, [rbx + PyTracebackObject.tb_lineno]
    mov [rbp - TP_LASTL], rax
    mov qword [rbp - TP_CNT], 0
.tp_samerun:
    inc qword [rbp - TP_CNT]
    cmp qword [rbp - TP_CNT], TB_RECURSIVE_CUTOFF
    jg .tp_next

    push rbx
    CSTRING rdi, `  File "`
    call tb_write_cstr
    pop rbx
    mov rax, [rbx + PyTracebackObject.tb_code]
    test rax, rax
    jz .tp_noname
    push rbx
    mov rdi, [rax + PyCodeObject.co_filename]
    call tb_write_str
    pop rbx
    push rbx
    CSTRING rdi, `", line `
    call tb_write_cstr
    pop rbx
    push rbx
    mov rdi, [rbx + PyTracebackObject.tb_lineno]
    call tb_write_dec
    pop rbx
    push rbx
    CSTRING rdi, ", in "
    call tb_write_cstr
    pop rbx
    push rbx
    mov rax, [rbx + PyTracebackObject.tb_code]
    mov rdi, [rax + PyCodeObject.co_name]
    call tb_write_str
    pop rbx
    push rbx
    CSTRING rdi, `\n`
    call tb_write_cstr
    pop rbx
    mov rax, [rbx + PyTracebackObject.tb_code]
    mov rdi, [rax + PyCodeObject.co_filename]
    mov rsi, [rbx + PyTracebackObject.tb_lineno]
    mov rdx, rax
    mov rcx, [rbx + PyTracebackObject.tb_lasti]
    test rcx, rcx
    js .tp_neg_lasti
    sar rcx, 1                      ; byte offset -> code units
.tp_neg_lasti:
    push rbx
    call tb_write_source
    pop rbx
    jmp .tp_next
.tp_noname:
    push rbx
    CSTRING rdi, `?", line ?\n`
    call tb_write_cstr
    pop rbx
.tp_next:
    mov rax, [rbx + PyTracebackObject.tb_next]
    mov [rbp - TP_TB], rax
    jmp .tp_frame

.tp_tail_repeat:
    mov rdi, [rbp - TP_CNT]
    cmp rdi, TB_RECURSIVE_CUTOFF
    jle .tp_body
    call tb_print_repeated

.tp_body:
    ; A syntax error shows where it happened before it says what it was, the
    ; way CPython does: the file and line, the source of that line, and a caret
    ; under the column.  Its args carry (msg, (filename, lineno, offset, text)).
    mov rdi, [rbp - TP_EXC]
    call tb_syntax_header
    mov [rbp - TP_MSG], rax     ; msg in place of str(exc), owned, or 0

    ; "TypeName: str(exc)", with the colon omitted when str(exc) is empty.
    mov rdi, [rbp - TP_EXC]
    mov rdi, [rdi + PyObject.ob_type]
    call tb_write_exc_typename

    mov rdi, [rbp - TP_MSG]
    test rdi, rdi
    jz .tp_str_exc
    ; A message of None prints nothing after the type (print_exception_message).
    lea rcx, [rel none_singleton]
    cmp rdi, rcx
    je .tp_msg_done
    call obj_str                ; err: 0 checked below
    jmp .tp_have_str
.tp_str_exc:
    mov rdi, [rbp - TP_EXC]
    call obj_str                ; err: 0 checked below
.tp_have_str:
    test rax, rax
    jz .tp_str_failed
    mov [rbp - TP_TMP], rax
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .tp_release
    cmp qword [rax + PyStrObject.ob_size], 0
    je .tp_release
    CSTRING rdi, ": "
    call tb_write_cstr
    mov rdi, [rbp - TP_TMP]
    call tb_write_str
.tp_release:
    mov rdi, [rbp - TP_TMP]
    call obj_decref
    jmp .tp_newline

.tp_str_failed:
    ; A __str__ that raises is reported in place of the text, and the error
    ; it raised is dropped (print_exception_message).
    call tb_drop_pending
    CSTRING rdi, ": <exception str() failed>"
    call tb_write_cstr
    jmp .tp_msg_done

.tp_msg_done:
.tp_newline:
    mov rdi, [rbp - TP_MSG]
    XDECREF_V rdi, rcx
    CSTRING rdi, `\n`
    call tb_write_cstr
    mov rdi, [rbp - TP_EXC]
    call tb_print_notes
    mov eax, 1                      ; something was printed
    pop rbx
    leave
    ret
.tp_skip:
.tp_out:
    xor eax, eax                    ; nothing printed: NULL, or a cycle
    pop rbx
    leave
    ret
END_FUNC tb_print_one

;; ============================================================================
;; tb_write_exc_typename(rdi = an exception's type) -> nothing; written
;;
;; CPython's print_exception_message: the class's __module__ and a dot unless
;; that is "__main__" or "builtins", then its __qualname__ --
;; "subprocess.CalledProcessError", "json.decoder.JSONDecodeError", plain
;; "ValueError".  A __module__ that is missing or not a str is written as
;; "<unknown>.", as CPython does.  A __qualname__ that cannot be read falls
;; back to tp_name (CPython reads ht_qualname directly, which cannot fail).
;; ============================================================================
TWN_TYPE  equ 8
TWN_KEY   equ 16
TWN_MOD   equ 24
TWN_QUAL  equ 32
TWN_FRAME equ 32
DEF_FUNC_LOCAL tb_write_exc_typename, TWN_FRAME
    mov [rbp - TWN_TYPE], rdi
    mov qword [rbp - TWN_MOD], 0
    mov qword [rbp - TWN_QUAL], 0
    CSTRING rdi, "__module__"
    call twn_get_str
    mov [rbp - TWN_MOD], rax
    test rax, rax
    jnz .twn_have_mod
    CSTRING rdi, "<unknown>."
    call tb_write_cstr
    jmp .twn_qual
.twn_have_mod:
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "__main__"
    call ap_strcmp
    test eax, eax
    jz .twn_qual
    mov rax, [rbp - TWN_MOD]
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "builtins"
    call ap_strcmp
    test eax, eax
    jz .twn_qual
    mov rdi, [rbp - TWN_MOD]
    call tb_write_str
    CSTRING rdi, "."
    call tb_write_cstr
.twn_qual:
    CSTRING rdi, "__qualname__"
    call twn_get_str
    mov [rbp - TWN_QUAL], rax
    test rax, rax
    jz .twn_plain
    mov rdi, rax
    call tb_write_str
    jmp .twn_release
.twn_plain:
    mov rax, [rbp - TWN_TYPE]
    mov rdi, [rax + PyTypeObject.tp_name]
    call tb_write_cstr
.twn_release:
    mov rdi, [rbp - TWN_MOD]
    test rdi, rdi
    jz .twn_no_mod
    call obj_decref
.twn_no_mod:
    mov rdi, [rbp - TWN_QUAL]
    test rdi, rdi
    jz .twn_out
    call obj_decref
.twn_out:
    leave
    ret

;; twn_get_str(rdi = attribute name C string) -> rax = that attribute of
;; [rbp - TWN_TYPE] when it is an exact str, owned, else 0.  A local
;; subroutine on tb_write_exc_typename's frame, reached by `call` from it.
twn_get_str:
    sub rsp, 8
    call str_from_cstr_heap
    mov [rbp - TWN_KEY], rax
    mov rdi, [rbp - TWN_TYPE]
    mov rsi, rax
    extern obj_getattr_opt
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    push rax
    sub rsp, 8
    mov rdi, [rbp - TWN_KEY]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .tgs_miss
    V_TEST_PTR rax, rcx
    ja .tgs_drop
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    je .tgs_out
.tgs_drop:
    mov rdi, rax
    DECREF_V rdi, rcx
    xor eax, eax
    jmp .tgs_out
.tgs_miss:
    call tb_drop_pending        ; a lookup that raised is a miss, not an error
    xor eax, eax
.tgs_out:
    add rsp, 8
    ret
END_FUNC tb_write_exc_typename

;; ============================================================================
;; tb_syntax_header(rdi = PyObject *exc) -> rax = the message to print in place
;; of str(exc), owned, or 0 to print the exception as any other
;;
;; CPython's print_exception_file_and_line.  A syntax error's location is read
;; from its attributes (parse_syntax_error): msg, filename (None is
;; "<string>"), lineno and offset, which must be ints (offset may be None),
;; end_lineno and end_offset, which may also be missing, and text.  If any of
;; that fails -- lineno None is the usual case -- nothing is printed here and
;; the exception reports as any other, str() and all.  Otherwise this prints
;; the File line and the text with its carets, and the caller prints msg on
;; the message line instead of str(exc).
;;
;; print_error_text works on the UTF-8 bytes of the text, as CPython's does:
;; the offset is 1-based; leading spaces, tabs and form feeds come off the
;; text and the offset with them; the offset is clipped to the length; a text
;; with embedded newlines is printed from the line the offset falls on; and a
;; caret left of the text is not printed.  end_offset sets how many carets.
;; ============================================================================
SH_EXC    equ 8
SH_MSG    equ 16            ; msg, owned
SH_FILE   equ 24            ; filename, owned (0 for None: "<string>")
SH_TEXT   equ 32            ; text, owned, or 0
SH_LINENO equ 40
SH_OFF    equ 48
SH_ENDL   equ 56
SH_ENDO   equ 64
SH_REP    equ 72            ; caret repetitions
SH_P      equ 80            ; the text being printed, a byte pointer
SH_LEN    equ 88
SH_TMP    equ 96
SH_FRAME  equ 96            ; + 0 pushes = 96, 16-aligned
DEF_FUNC tb_syntax_header, SH_FRAME
    mov [rbp - SH_EXC], rdi
    mov qword [rbp - SH_MSG], 0
    mov qword [rbp - SH_FILE], 0
    mov qword [rbp - SH_TEXT], 0
    lea rsi, [rel exc_SyntaxError_type]
    call exc_isinstance         ; err: a static type is never refused
    test eax, eax
    jz .sh_none

    CSTRING rsi, "msg"
    call sh_attr
    test rax, rax
    jz .sh_fail
    mov [rbp - SH_MSG], rax

    CSTRING rsi, "filename"
    call sh_attr
    test rax, rax
    jz .sh_fail
    lea rcx, [rel none_singleton]
    cmp rax, rcx
    jne .sh_have_file
    mov rdi, rax
    call obj_decref
    xor eax, eax
.sh_have_file:
    mov [rbp - SH_FILE], rax

    CSTRING rsi, "lineno"
    xor edx, edx                ; None is not a line
    call sh_attr_int
    test edx, edx
    jz .sh_fail
    mov [rbp - SH_LINENO], rax

    CSTRING rsi, "offset"
    mov edx, 1                  ; None is -1
    call sh_attr_int
    test edx, edx
    jz .sh_fail
    mov [rbp - SH_OFF], rax

    CSTRING rsi, "end_lineno"
    mov edx, 2                  ; missing or None is lineno
    call sh_attr_int
    test edx, edx
    jz .sh_fail
    cmp edx, 2
    jne .sh_endl
    mov rax, [rbp - SH_LINENO]
.sh_endl:
    mov [rbp - SH_ENDL], rax

    CSTRING rsi, "end_offset"
    mov edx, 3                  ; missing or None is -1
    call sh_attr_int
    test edx, edx
    jz .sh_fail
    mov [rbp - SH_ENDO], rax

    CSTRING rsi, "text"
    call sh_attr
    test rax, rax
    jz .sh_fail
    lea rcx, [rel none_singleton]
    cmp rax, rcx
    jne .sh_have_text
    mov rdi, rax
    call obj_decref
    xor eax, eax
.sh_have_text:
    mov [rbp - SH_TEXT], rax

    ; "  File "<filename>", line <lineno>"
    CSTRING rdi, `  File "`
    call tb_write_cstr
    mov rdi, [rbp - SH_FILE]
    test rdi, rdi
    jnz .sh_file_obj
    CSTRING rdi, "<string>"
    call tb_write_cstr
    jmp .sh_file_done
.sh_file_obj:
    call tb_write_obj_str
.sh_file_done:
    CSTRING rdi, `", line `
    call tb_write_cstr
    mov rdi, [rbp - SH_LINENO]
    call tb_write_dec
    CSTRING rdi, `\n`
    call tb_write_cstr

    ; The text, when it is a str.
    mov rax, [rbp - SH_TEXT]
    test rax, rax
    jz .sh_done
    V_TEST_PTR rax, rcx
    ja .sh_done
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .sh_done
    mov rcx, [rax + PyStrObject.ob_size]          ; line_size, in bytes
    ; An error that ends on a later line is highlighted to the end of this
    ; one; and no more carets than the text has room for.
    mov rdx, [rbp - SH_ENDL]
    cmp rdx, [rbp - SH_LINENO]
    jle .sh_endo_same
    mov [rbp - SH_ENDO], rcx
.sh_endo_same:
    lea rdx, [rcx + 1]
    cmp [rbp - SH_ENDO], rdx
    jle .sh_endo_ok
    mov [rbp - SH_ENDO], rdx
.sh_endo_ok:

    ; print_error_text.  The repetitions come from the offsets as given.
    mov qword [rbp - SH_REP], 1
    mov rdx, [rbp - SH_ENDO]
    test rdx, rdx
    jle .sh_rep_done
    cmp rdx, [rbp - SH_OFF]
    jle .sh_rep_done
    sub rdx, [rbp - SH_OFF]
    mov [rbp - SH_REP], rdx
.sh_rep_done:
    lea rsi, [rax + PyStrObject.data]
    dec qword [rbp - SH_OFF]                     ; 1-based to 0-based
.sh_strip:
    mov dl, [rsi]
    cmp dl, ' '
    je .sh_strip_one
    cmp dl, 9
    je .sh_strip_one
    cmp dl, 12
    jne .sh_stripped
.sh_strip_one:
    inc rsi
    dec qword [rbp - SH_OFF]
    jmp .sh_strip
.sh_stripped:
    ; strlen, then without a trailing newline.
    xor ecx, ecx
.sh_strlen:
    cmp byte [rsi + rcx], 0
    je .sh_strlen_done
    inc rcx
    jmp .sh_strlen
.sh_strlen_done:
    test rcx, rcx
    jz .sh_len_ok
    cmp byte [rsi + rcx - 1], 10
    jne .sh_len_ok
    dec rcx
.sh_len_ok:
    mov [rbp - SH_LEN], rcx
    cmp [rbp - SH_OFF], rcx
    jle .sh_clip_ok
    mov [rbp - SH_OFF], rcx
.sh_clip_ok:
    ; Skip past newlines embedded before the offset.
.sh_nl:
    xor ecx, ecx
.sh_nl_find:
    mov dl, [rsi + rcx]
    test dl, dl
    jz .sh_nl_done
    cmp dl, 10
    je .sh_nl_found
    inc rcx
    jmp .sh_nl_find
.sh_nl_found:
    cmp rcx, [rbp - SH_OFF]
    jge .sh_nl_done
    inc rcx
    add rsi, rcx
    sub [rbp - SH_LEN], rcx
    sub [rbp - SH_OFF], rcx
    jmp .sh_nl
.sh_nl_done:
    mov [rbp - SH_P], rsi
    CSTRING rdi, "    "
    call tb_write_cstr
    mov rdi, [rbp - SH_P]
    call tb_write_cstr
    mov rax, [rbp - SH_P]
    add rax, [rbp - SH_LEN]
    cmp byte [rax], 10
    je .sh_text_nl
    CSTRING rdi, `\n`
    call tb_write_cstr
.sh_text_nl:
    cmp qword [rbp - SH_OFF], 0
    jl .sh_done
    CSTRING rdi, "    "
    call tb_write_cstr
.sh_pad:
    dec qword [rbp - SH_OFF]
    js .sh_carets
    CSTRING rdi, " "
    call tb_write_cstr
    jmp .sh_pad
.sh_carets:
    cmp qword [rbp - SH_REP], 0
    jle .sh_caret_end
    CSTRING rdi, "^"
    call tb_write_cstr
    dec qword [rbp - SH_REP]
    jmp .sh_carets
.sh_caret_end:
    CSTRING rdi, `\n`
    call tb_write_cstr

.sh_done:
    ; The message line shows msg rather than str(exc).
    mov rax, [rbp - SH_MSG]
    mov qword [rbp - SH_MSG], 0
    jmp .sh_out
.sh_fail:
.sh_none:
    xor eax, eax
.sh_out:
    mov [rbp - SH_TMP], rax
    mov rdi, [rbp - SH_MSG]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SH_FILE]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SH_TEXT]
    XDECREF_V rdi, rcx
    mov rax, [rbp - SH_TMP]
    leave
    ret

;; sh_attr(rsi = attribute name C string) -> rax = that attribute of
;; [rbp - SH_EXC], owned, or 0 with nothing pending.  A local subroutine on
;; tb_syntax_header's frame, reached by `call` from it.
sh_attr:
    sub rsp, 8
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - SH_TMP], rax
    mov rdi, [rbp - SH_EXC]
    mov rsi, rax
    call obj_getattr_opt        ; err: dropped below
    push rax
    sub rsp, 8
    mov rdi, [rbp - SH_TMP]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jnz .sha_out
    call tb_drop_pending
    xor eax, eax
.sha_out:
    add rsp, 8
    ret

;; sh_attr_int(rsi = attribute name C string, edx = what a missing or None
;; attribute means: 0 = failure, 1 = None is -1 and missing fails, 2 = both
;; mean "use lineno", 3 = both are -1) -> rax = the value, edx = 0 on
;; failure, else edx = 1 (or 2 for "use lineno").  An int the size of a C
;; ssize_t; anything else fails, as PyLong_AsSsize_t does.
sh_attr_int:
    push rdx
    call sh_attr
    pop rdx
    test rax, rax
    jz .shi_missing
    lea rcx, [rel none_singleton]
    cmp rax, rcx
    je .shi_none
    V_IS_INT rax, rcx
    jae .shi_imm
    push rdx
    push rax
    mov rdi, rax
    extern int_fits_i64
    call int_fits_i64
    pop rdi
    pop rdx
    test eax, eax
    jz .shi_bad_obj
    push rdi
    sub rsp, 8
    extern int_to_i64
    call int_to_i64
    add rsp, 8
    pop rdi
    push rax
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    mov edx, 1
    ret
.shi_imm:
    V_TO_I64 rax
    mov edx, 1
    ret
.shi_bad_obj:
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    xor edx, edx
    ret
.shi_none:
    ; None is a singleton: dropping the reference cannot free it.
    DECREF_V rax, rcx
    jmp .shi_absent
.shi_missing:
    cmp edx, 1
    je .shi_fail
.shi_absent:
    test edx, edx
    jz .shi_fail
    cmp edx, 2
    je .shi_lineno
    mov rax, -1
    mov edx, 1
    ret
.shi_lineno:
    mov edx, 2
    ret
.shi_fail:
    xor edx, edx
    ret
END_FUNC tb_syntax_header

;; ============================================================================
;; tb_write_obj_str(rdi = any object) -> nothing; writes str(it), or nothing
;; if str() raises (the error is dropped).
;; ============================================================================
TWO_TMP   equ 8
TWO_FRAME equ 16
DEF_FUNC tb_write_obj_str, TWO_FRAME
    call obj_str                ; err: dropped below
    test rax, rax
    jz .two_fail
    mov [rbp - TWO_TMP], rax
    mov rdi, rax
    call tb_write_str
    mov rdi, [rbp - TWO_TMP]
    call obj_decref
    leave
    ret
.two_fail:
    call tb_drop_pending
    leave
    ret
END_FUNC tb_write_obj_str


;; ============================================================================
;; (was src/except.asm)
;; ============================================================================

section .text

;; ============================================================================
;; exc_table_find_handler(PyCodeObject *code, int bytecode_offset_halfwords)
;; -> rax = handler target (in halfwords), rdx = stack depth, rcx = push_lasti
;; -> rax = -1 if no handler found
;;
;; bytecode_offset_halfwords = (rbx - &code.co_code) / 2
;;
;; rdi = code object
;; esi = bytecode offset in instruction units (halfwords, i.e., 2-byte units)
;; ============================================================================
DEF_FUNC exc_table_find_handler, 8            ; 5 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov r12d, esi           ; r12d = target offset (in instruction units)

    ; Get co_exceptiontable (PyBytesObject*)
    mov rax, [rdi + PyCodeObject.co_exceptiontable]
    test rax, rax
    jz .not_found

    ; Get table data pointer and size
    mov r13, [rax + PyBytesObject.ob_size]  ; r13 = table length
    test r13, r13
    jz .not_found
    lea r14, [rax + PyBytesObject.data]     ; r14 = table data start
    xor r15d, r15d                          ; r15 = current position in table

.scan_entry:
    cmp r15, r13
    jge .not_found

    ; Read start (unsigned varint)
    call .read_varint
    mov ebx, eax            ; ebx = start

    ; Read length (unsigned varint)
    ; NOTE: .read_varint clobbers ecx/esi, so use r8/r9 for length/target
    call .read_varint
    mov r8d, eax            ; r8d = length (safe from .read_varint)

    ; Read target (unsigned varint)
    call .read_varint
    mov r9d, eax            ; r9d = target (safe from .read_varint)

    ; Read depth_lasti (unsigned varint)
    call .read_varint
    ; eax = depth_lasti: depth = eax >> 1, push_lasti = eax & 1
    mov edi, eax            ; edi = depth_lasti

    ; Check if bytecode_offset is in range [start, start+length)
    cmp r12d, ebx
    jb .scan_entry           ; offset < start, try next
    lea edx, [ebx + r8d]    ; edx = start + length
    cmp r12d, edx
    jge .scan_entry          ; offset >= start + length, try next

    ; Found a matching handler!
    ; Return: rax = target, edx = depth, ecx = push_lasti
    mov eax, r9d            ; handler target in instruction units
    mov ecx, edi
    and ecx, 1              ; push_lasti flag
    shr edi, 1
    mov edx, edi            ; stack depth

    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.not_found:
    mov rax, -1
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

; Internal: read an unsigned varint from table at r14+r15
; Returns value in eax, advances r15
; Big-endian 6-bit chunks: first byte = high bits, bit 6 = continue
; Algorithm: val = b & 63; while (b & 64) { val <<= 6; b = next; val |= b & 63; }
.read_varint:
    cmp r15, r13
    jge .varint_zero         ; safety: don't read past end
    movzx edx, byte [r14 + r15]
    inc r15
    mov eax, edx
    and eax, 0x3f           ; initial value = bits 0-5 of first byte

.varint_loop:
    test edx, 0x40          ; check continue bit
    jz .varint_done
    cmp r15, r13
    jge .varint_done         ; safety
    shl eax, 6              ; shift accumulated value LEFT
    movzx edx, byte [r14 + r15]
    inc r15
    mov ecx, edx
    and ecx, 0x3f
    or eax, ecx             ; OR in new 6 bits at bottom
    jmp .varint_loop

.varint_zero:
    xor eax, eax
.varint_done:
    ret
END_FUNC exc_table_find_handler
