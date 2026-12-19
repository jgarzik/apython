; io_stringio.asm - _io.StringIO, an in-memory text stream
;
; Companion to io.asm and io_bytesio.asm: a heaptype over _TextIOBase with a
; patched tp_basicsize.  Stores UTF-8 bytes in a contiguous growing buffer
; along with cached codepoint count, codepoint/byte cursor, ASCII fast-path
; flag, newline translation mode, and universal-newline seen bitmask.

%include "macros.inc"
%include "object.inc"
%include "io.inc"

; --- from io.asm / io_bytesio.asm ---
extern exc_MemoryError_type
extern mem_fits
extern dict_set_str
extern io_bases1
extern io_set_number
extern io_copy_bounded
extern io_append_i64
extern io_add_method
extern io_add_property
extern im_modattr
extern im_n_module
extern im_n_init
extern im_n_read
extern im_n_write
extern im_n_seek
extern im_n_tell
extern im_n_truncate
extern im_n_close
extern im_n_flush
extern im_n_readable
extern im_n_writable
extern im_n_seekable
extern im_a_closed
extern io_msg_negseek
extern io_msg_negsize
extern io_msg_whence
extern io_msg_whence2

; --- runtime / objects ---
extern ap_malloc
extern ap_realloc
extern ap_free
extern ap_memcpy
extern ap_memmove
extern ap_memset
extern dict_add_new
extern dict_new
extern dict_copy_shallow
extern dict_method_update
extern dict_type
extern instance_new
extern int_is_integer
extern obj_decref
extern obj_as_index
extern str_alloc_bytes
extern str_from_cstr_heap
extern str_type
extern bool_true
extern bool_false
extern exc_ValueError_type
extern exc_TypeError_type
extern exc_OSError_type
extern exc_StopIteration_type
extern set_exception
extern tuple_new
extern tuple_type
extern type_from_parts
extern type_is_subtype
extern type_stamp_methods
extern type_type
extern gc_visit_inst_dict
extern dunder_call_1
extern math_bind_kw_named

global io_make_stringio
global io_stringio_type
global stringio_write_utf8
global im_n_StringIO

section .rodata

im_n_StringIO:          db "StringIO", 0
sio_n_getvalue:         db "getvalue", 0
sio_n_readline:         db "readline", 0
sio_n_iter:             db "__iter__", 0
sio_n_next:             db "__next__", 0
sio_n_getstate:         db "__getstate__", 0
sio_n_setstate:         db "__setstate__", 0
sio_a_line_buffering:   db "line_buffering", 0
sio_a_newlines:         db "newlines", 0
sio_a_doc:              db "__doc__", 0
sio_doc_str:            db "StringIO(initial_value='', newline='\n')", 10, "--", 10, 10, "Text I/O implementation using an in-memory buffer.", 0

sio_kw_initval:         db "initial_value", 0
sio_kw_newline:         db "newline", 0
sio_kw_fn:              db "StringIO", 0
align 8
sio_init_kwnames:
    dq sio_kw_initval
    dq sio_kw_newline
    dq 0

sio_nl_lf_s:            db 10, 0
sio_nl_cr_s:            db 13, 0
sio_nl_crlf_s:          db 13, 10, 0
sio_nl_empty_s:         db 0

sio_msg_uninit:         db "I/O operation on uninitialized object", 0
sio_msg_closed:         db "I/O operation on closed file", 0
sio_msg_str_prefix:     db "string argument expected, got '", 0
sio_msg_nl_type:        db "newline must be str or None, not ", 0
sio_msg_init_type:      db "initial_value must be str or None, not ", 0
sio_msg_bad_nl:         db "illegal newline value", 0
sio_msg_nonzero_seek:   db "Can't do nonzero cur-relative seeks", 0
sio_msg_neg_pos:        db "position value cannot be negative", 0
sio_msg_setstate_t:     db "StringIO.__setstate__ argument should be 4-tuple", 0
sio_msg_setstate_p:     db "third item of state must be an integer", 0
sio_msg_setstate_d:     db "fourth item of state should be a dict", 0
sio_msg_readline_ret:   db "readline() should have returned a str object", 0

section .data
align 8
io_stringio_type:       dq 0
stringio_base_dealloc:  dq 0

section .text

;; ============================================================================
;; sio_check_ok(rdi = self) -> rax = 0 if initialized, -1 with ValueError
;; Fails: -1
;; ============================================================================
DEF_FUNC_BARE_LOCAL sio_check_ok
    test qword [rdi + PyStringIOObject.sio_flags], SIO_OK
    jz .uninit
    xor eax, eax
    ret
.uninit:
    push rbp
    mov rbp, rsp
    and rsp, -16
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel sio_msg_uninit]
    call set_exception
    mov rax, -1
    leave
    ret
END_FUNC sio_check_ok

;; ============================================================================
;; sio_check_open(rdi = self) -> rax = 0 if open, -1 with ValueError
;; Fails: -1
;; ============================================================================
DEF_FUNC_BARE_LOCAL sio_check_open
    mov rax, [rdi + PyStringIOObject.sio_flags]
    and eax, (SIO_OK | SIO_CLOSED)
    cmp eax, SIO_OK
    jne .not_open
    xor eax, eax
    ret
.not_open:
    push rbp
    mov rbp, rsp
    and rsp, -16
    test qword [rdi + PyStringIOObject.sio_flags], SIO_OK
    jz .uninit
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel sio_msg_closed]
    call set_exception
    mov rax, -1
    leave
    ret
.uninit:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel sio_msg_uninit]
    call set_exception
    mov rax, -1
    leave
    ret
END_FUNC sio_check_open

;; ============================================================================
;; sio_type_err_quoted(rdi = prefix cstr, rsi = obj Value, edx = add_quote)
;;   -> rax = 0, sets TypeError(prefix + typename(obj) + ("'" if edx else ""))
;; Fails: 0
;; ============================================================================
STQ_PRE   equ 8
STQ_QUOTE equ 16
STQ_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL sio_type_err_quoted, STQ_FRAME
    push rbx
    push r12
    mov [rbp - STQ_PRE], rdi
    mov [rbp - STQ_QUOTE], rdx
    mov rbx, rsi

    ; Determine type name C-string in r12
    V_TEST_PTR rbx, rax
    jbe .stq_heap
    ; Immediate: int or float
    V_IS_INT rbx, rax
    jae .stq_int
    CSTRING r12, "float"
    jmp .stq_fmt
.stq_int:
    CSTRING r12, "int"
    jmp .stq_fmt
.stq_heap:
    mov rax, [rbx + PyObject.ob_type]
    mov r12, [rax + PyTypeObject.tp_name]

.stq_fmt:
    TS_LEA rdi, ts_errbuf
    mov rsi, [rbp - STQ_PRE]
    mov edx, 180
    call io_copy_bounded
    mov rdi, rax
    mov rsi, r12
    mov edx, 64
    call io_copy_bounded
    cmp qword [rbp - STQ_QUOTE], 0
    je .stq_set
    mov byte [rax], "'"
    mov byte [rax + 1], 0
.stq_set:
    lea rdi, [rel exc_TypeError_type]
    TS_LEA rsi, ts_errbuf
    call set_exception
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC sio_type_err_quoted

;; ============================================================================
;; sio_is_str(rdi = Value) -> eax = 1 if str or str subclass, 0 otherwise
;; ============================================================================
DEF_FUNC_LOCAL sio_is_str, 8    ; + 1 push = 16, 16-aligned
    push rbx
    V_TEST_PTR rdi, rax
    ja .sis_no
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .sis_yes
    mov rdi, rax
    lea rsi, [rel str_type]
    call type_is_subtype
    pop rbx
    leave
    ret
.sis_yes:
    mov eax, 1
    pop rbx
    leave
    ret
.sis_no:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sio_is_str

;; ============================================================================
;; sio_parse_size_or_none(rdi = Value) -> rax = size (None -> -1), or -2 on err
;; Fails: -2 (custom sentinel because -1 is valid unlimited size)
;; ============================================================================
DEF_FUNC_LOCAL sio_parse_size_or_none, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    IS_NONE rbx
    je .sps_none
    V_IS_INT rbx, rax
    jae .sps_imm_int
    mov rdi, rbx
    call obj_as_index
    ERR_M1 .sps_err
    pop rbx
    leave
    ret
.sps_err:
    mov rax, -2
    pop rbx
    leave
    ret
.sps_imm_int:
    mov rax, rbx
    V_TO_I64 rax
.sps_ok:
    pop rbx
    leave
    ret
.sps_none:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC sio_parse_size_or_none

;; ============================================================================
;; sio_reserve(rdi = self, rsi = needed_bytes) -> eax = 1 ok, 0 OOM
;; Doubling growth with 64-byte floor.
;; ============================================================================
DEF_FUNC_LOCAL sio_reserve, 16  ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    test r12, r12
    js .sr_fail
    cmp r12, [rbx + PyStringIOObject.sio_cap]
    jle .sr_ok
    mov rax, [rbx + PyStringIOObject.sio_cap]
    test rax, rax
    jnz .sr_double
    mov eax, 64
.sr_double:
    add rax, rax
    cmp rax, r12
    jge .sr_have_cap
    mov rax, r12
.sr_have_cap:
    mov rsi, rax
    mov rdi, rax
    call mem_fits
    ERR_NULL .sr_fail
    mov rax, rsi
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    mov rsi, rax
    mov r12, rax
    call ap_realloc
    test rax, rax
    jz .sr_fail
    mov [rbx + PyStringIOObject.sio_buf], rax
    mov [rbx + PyStringIOObject.sio_cap], r12
.sr_ok:
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret
.sr_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC sio_reserve

;; ============================================================================
;; sio_utf8_count_cp(rdi = buf, rsi = nbytes) -> rax = codepoint count
;; Counts bytes not matching UTF-8 continuation pattern (b & 0xc0) != 0x80.
;; ============================================================================
DEF_FUNC_BARE_LOCAL sio_utf8_count_cp
    xor eax, eax
    xor ecx, ecx
.succ_loop:
    cmp rcx, rsi
    jge .succ_done
    movzx edx, byte [rdi + rcx]
    and edx, 0xc0
    cmp edx, 0x80
    je .succ_next
    inc rax
.succ_next:
    inc rcx
    jmp .succ_loop
.succ_done:
    ret
END_FUNC sio_utf8_count_cp

;; ============================================================================
;; sio_utf8_advance_cp(rdi = buf, rsi = total_bytes, rdx = start_byte,
;;                     rcx = max_cp) -> rax = end_byte, rdx = cp_advanced
;; Advances up to max_cp UTF-8 codepoints starting at start_byte.
;; ============================================================================
DEF_FUNC_BARE_LOCAL sio_utf8_advance_cp
    mov r8, rdx                 ; r8 = current byte index
    xor r9d, r9d                ; r9 = cp count advanced
.suac_loop:
    cmp r9, rcx
    jge .suac_done
    cmp r8, rsi
    jge .suac_done
    movzx eax, byte [rdi + r8]
    inc r9
    cmp al, 0x80
    jb .suac_1
    cmp al, 0xe0
    jb .suac_2
    cmp al, 0xf0
    jb .suac_3
    add r8, 4
    jmp .suac_loop
.suac_1:
    inc r8
    jmp .suac_loop
.suac_2:
    add r8, 2
    jmp .suac_loop
.suac_3:
    add r8, 3
    jmp .suac_loop
.suac_done:
    cmp r8, rsi
    jle .suac_ret
    mov r8, rsi
.suac_ret:
    mov rax, r8
    mov rdx, r9
    ret
END_FUNC sio_utf8_advance_cp

;; ============================================================================
;; sio_sync_byte_pos(rdi = self) -> rax = byte offset of sio_pos (clamped)
;; Updates sio_byte_pos to match sio_pos.  O(1) for ASCII, 0, or >= sio_chars.
;; ============================================================================
DEF_FUNC_BARE_LOCAL sio_sync_byte_pos
    mov rcx, [rdi + PyStringIOObject.sio_pos]
    test rcx, rcx
    jz .ssbp_zero
    cmp rcx, [rdi + PyStringIOObject.sio_chars]
    jae .ssbp_end
    test qword [rdi + PyStringIOObject.sio_flags], SIO_NONASCII
    jz .ssbp_ascii
    ; Non-ASCII middle position: walk UTF-8 from 0
    push rdi
    mov rsi, [rdi + PyStringIOObject.sio_bytes]
    mov rdi, [rdi + PyStringIOObject.sio_buf]
    xor edx, edx
    call sio_utf8_advance_cp
    pop rdi
    mov [rdi + PyStringIOObject.sio_byte_pos], rax
    ret
.ssbp_zero:
    xor eax, eax
    mov [rdi + PyStringIOObject.sio_byte_pos], rax
    ret
.ssbp_end:
    mov rax, [rdi + PyStringIOObject.sio_bytes]
    mov [rdi + PyStringIOObject.sio_byte_pos], rax
    ret
.ssbp_ascii:
    mov [rdi + PyStringIOObject.sio_byte_pos], rcx
    mov rax, rcx
    ret
END_FUNC sio_sync_byte_pos

;; ============================================================================
;; sio_scan_byte(rdi = buf, rsi = start, rdx = end, ecx = needle byte)
;;   -> rax = byte index of first match in [start, end), or -1
;; SSE2 pcmpeqb + pmovmskb + tzcnt for >= 16 bytes, scalar tail.
;; ============================================================================
DEF_FUNC_BARE_LOCAL sio_scan_byte
    mov r8, rsi
    lea r9, [r8 + 16]
    cmp r9, rdx
    ja .ssb_scalar
    movd xmm1, ecx
    punpcklbw xmm1, xmm1
    punpcklwd xmm1, xmm1
    pshufd xmm1, xmm1, 0
.ssb_vec:
    movdqu xmm0, [rdi + r8]
    pcmpeqb xmm0, xmm1
    pmovmskb eax, xmm0
    test eax, eax
    jnz .ssb_vec_hit
    add r8, 16
    lea r9, [r8 + 16]
    cmp r9, rdx
    jbe .ssb_vec
.ssb_scalar:
    cmp r8, rdx
    jge .ssb_none
    cmp byte [rdi + r8], cl
    je .ssb_hit
    inc r8
    jmp .ssb_scalar
.ssb_vec_hit:
    tzcnt eax, eax
    add rax, r8
    ret
.ssb_hit:
    mov rax, r8
    ret
.ssb_none:
    mov rax, -1
    ret
END_FUNC sio_scan_byte

;; ============================================================================
;; sio_write_bytes_raw(rdi = self, rsi = data, rdx = nbytes, rcx = nchars)
;;   -> rax = 0 ok, -1 OOM
;; Caller MUST hold OBJ_LOCK(self) and have verified self is open.
;; Appends, NUL-pads gaps past EOF, or overwrites middle bytes cleanly.
;; ============================================================================
SWB_SELF   equ 8
SWB_DATA   equ 16
SWB_NBYTES equ 24
SWB_NCHARS equ 32
SWB_OVER_B equ 40               ; overwritten byte span (mid-buffer write)
SWB_TAIL_B equ 48               ; tail byte count after overwritten span
SWB_FRAME  equ 48               ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL sio_write_bytes_raw, SWB_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - SWB_SELF], rdi
    mov [rbp - SWB_DATA], rsi
    mov [rbp - SWB_NBYTES], rdx
    mov [rbp - SWB_NCHARS], rcx

    test rdx, rdx
    jz .swb_ok

    ; Mark NONASCII if incoming bytes != incoming chars
    cmp rdx, rcx
    je .swb_check_pos
    or qword [rbx + PyStringIOObject.sio_flags], SIO_NONASCII

.swb_check_pos:
    mov rax, [rbx + PyStringIOObject.sio_pos]
    mov r8, [rbx + PyStringIOObject.sio_chars]
    cmp rax, r8
    jb .swb_middle
    ja .swb_gap

    ; --- Fast path: append at exact end (sio_pos == sio_chars) ---
    mov r12, [rbx + PyStringIOObject.sio_bytes]
    lea rsi, [r12 + rdx]
    cmp rsi, [rbx + PyStringIOObject.sio_cap]
    jle .swb_append_copy
    mov rdi, rbx
    call sio_reserve
    test eax, eax
    jz .swb_oom
.swb_append_copy:
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    add rdi, r12
    mov rsi, [rbp - SWB_DATA]
    mov rdx, [rbp - SWB_NBYTES]
    ; Inline tiny copy (<= 8 bytes) to avoid call overhead on short writes
    cmp rdx, 8
    ja .swb_append_memcpy
    xor ecx, ecx
.swb_tiny_loop:
    cmp rcx, rdx
    jge .swb_append_done
    mov al, [rsi + rcx]
    mov [rdi + rcx], al
    inc rcx
    jmp .swb_tiny_loop
.swb_append_memcpy:
    call ap_memcpy
.swb_append_done:
    mov rdx, [rbp - SWB_NBYTES]
    mov rcx, [rbp - SWB_NCHARS]
    add r12, rdx
    mov [rbx + PyStringIOObject.sio_bytes], r12
    mov [rbx + PyStringIOObject.sio_byte_pos], r12
    add [rbx + PyStringIOObject.sio_chars], rcx
    mov rax, [rbx + PyStringIOObject.sio_chars]
    mov [rbx + PyStringIOObject.sio_pos], rax
    jmp .swb_ok

.swb_gap:
    ; --- Write past end: zero-fill (sio_pos - sio_chars) NUL bytes ---
    mov r9, rax
    sub r9, r8                  ; r9 = gap NUL bytes (each NUL is 1 byte & 1 cp)
    mov r12, [rbx + PyStringIOObject.sio_bytes]
    lea rsi, [r12 + r9]
    add rsi, rdx
    mov rdi, rbx
    call sio_reserve
    test eax, eax
    jz .swb_oom
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    add rdi, r12
    xor esi, esi
    mov rdx, [rbx + PyStringIOObject.sio_pos]
    sub rdx, [rbx + PyStringIOObject.sio_chars]
    mov [rbp - SWB_OVER_B], rdx ; save gap len
    call ap_memset
    mov r9, [rbp - SWB_OVER_B]
    add r12, r9
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    add rdi, r12
    mov rsi, [rbp - SWB_DATA]
    mov rdx, [rbp - SWB_NBYTES]
    call ap_memcpy
    mov rdx, [rbp - SWB_NBYTES]
    mov rcx, [rbp - SWB_NCHARS]
    add r12, rdx
    mov [rbx + PyStringIOObject.sio_bytes], r12
    mov [rbx + PyStringIOObject.sio_byte_pos], r12
    mov rax, [rbx + PyStringIOObject.sio_pos]
    add rax, rcx
    mov [rbx + PyStringIOObject.sio_chars], rax
    mov [rbx + PyStringIOObject.sio_pos], rax
    jmp .swb_ok

.swb_middle:
    ; --- Overwrite inside [0, sio_chars) ---
    ; Fast ASCII sub-case when buffer and incoming are both ASCII
    test qword [rbx + PyStringIOObject.sio_flags], SIO_NONASCII
    jnz .swb_middle_utf8

    mov r12, [rbx + PyStringIOObject.sio_pos]
    lea rsi, [r12 + rdx]
    cmp rsi, [rbx + PyStringIOObject.sio_bytes]
    jle .swb_mid_ascii_fit
    mov rdi, rbx
    call sio_reserve
    test eax, eax
    jz .swb_oom
.swb_mid_ascii_fit:
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    add rdi, r12
    mov rsi, [rbp - SWB_DATA]
    mov rdx, [rbp - SWB_NBYTES]
    call ap_memcpy
    mov rdx, [rbp - SWB_NBYTES]
    add r12, rdx
    mov [rbx + PyStringIOObject.sio_pos], r12
    mov [rbx + PyStringIOObject.sio_byte_pos], r12
    cmp r12, [rbx + PyStringIOObject.sio_bytes]
    jle .swb_ok
    mov [rbx + PyStringIOObject.sio_bytes], r12
    mov [rbx + PyStringIOObject.sio_chars], r12
    jmp .swb_ok

.swb_middle_utf8:
    ; General UTF-8 overwrite: find byte span of min(nchars, sio_chars - sio_pos)
    mov r12, [rbx + PyStringIOObject.sio_byte_pos] ; start_byte
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    mov rsi, [rbx + PyStringIOObject.sio_bytes]
    mov rdx, r12
    mov rcx, [rbp - SWB_NCHARS]
    call sio_utf8_advance_cp    ; rax = end_byte, rdx = replaced_cp
    mov r8, rax
    sub r8, r12                 ; r8 = old_span_bytes
    mov r9, [rbx + PyStringIOObject.sio_bytes]
    sub r9, rax                 ; r9 = tail_bytes
    mov [rbp - SWB_OVER_B], r8
    mov [rbp - SWB_TAIL_B], r9

    ; new_total_bytes = sio_bytes - old_span_bytes + nbytes
    mov rsi, [rbx + PyStringIOObject.sio_bytes]
    sub rsi, r8
    add rsi, [rbp - SWB_NBYTES]
    mov rdi, rbx
    call sio_reserve
    test eax, eax
    jz .swb_oom

    ; Move tail if old_span_bytes != nbytes and tail_bytes > 0
    mov r8, [rbp - SWB_OVER_B]
    mov r9, [rbp - SWB_TAIL_B]
    mov rdx, [rbp - SWB_NBYTES]
    cmp r8, rdx
    je .swb_mid_utf8_copy
    test r9, r9
    jz .swb_mid_utf8_copy
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    lea rsi, [rdi + r12]
    add rsi, r8                 ; src = buf + start_byte + old_span
    add rdi, r12
    add rdi, rdx                ; dst = buf + start_byte + nbytes
    mov rdx, r9
    call ap_memmove

.swb_mid_utf8_copy:
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    add rdi, r12
    mov rsi, [rbp - SWB_DATA]
    mov rdx, [rbp - SWB_NBYTES]
    call ap_memcpy

    ; Update sizes & cursors
    mov rax, [rbx + PyStringIOObject.sio_bytes]
    sub rax, [rbp - SWB_OVER_B]
    add rax, [rbp - SWB_NBYTES]
    mov [rbx + PyStringIOObject.sio_bytes], rax

    mov rax, [rbx + PyStringIOObject.sio_pos]
    add rax, [rbp - SWB_NCHARS]
    mov [rbx + PyStringIOObject.sio_pos], rax
    cmp rax, [rbx + PyStringIOObject.sio_chars]
    jle .swb_mid_utf8_bpos
    mov [rbx + PyStringIOObject.sio_chars], rax
.swb_mid_utf8_bpos:
    add r12, [rbp - SWB_NBYTES]
    mov [rbx + PyStringIOObject.sio_byte_pos], r12

.swb_ok:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.swb_oom:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC sio_write_bytes_raw

;; ============================================================================
;; stringio_write_utf8(rdi = self, rsi = utf8_ptr, rdx = nbytes, rcx = nchars)
;;   -> rax = 0 ok, -1 with exception pending
;; Fails: -1
;; Core write entry shared by StringIO.write() and builtin_print fast path.
;; Handles all 5 newline modes, universal seennl tracking, and OBJ_LOCK.
;; ============================================================================
SWU_SELF   equ 8
SWU_DATA   equ 16
SWU_NBYTES equ 24
SWU_NCHARS equ 32
SWU_TMP    equ 40
SWU_ONHEAP equ 48
SWU_FRAME  equ 48               ; + 4 pushes = 80, 16-aligned
DEF_FUNC stringio_write_utf8, SWU_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov [rbp - SWU_SELF], rdi
    mov [rbp - SWU_DATA], rsi
    mov [rbp - SWU_NBYTES], rdx
    mov [rbp - SWU_NCHARS], rcx
    mov qword [rbp - SWU_TMP], 0
    mov qword [rbp - SWU_ONHEAP], 0

    call sio_check_open
    ERR_M1 .swu_fail

    mov rdx, [rbp - SWU_NBYTES]
    test rdx, rdx
    jz .swu_ok

    OBJ_LOCK rbx
    mov rax, [rbx + PyStringIOObject.sio_flags]
    test rax, SIO_CLOSED
    jnz .swu_unlock_closed
    and eax, SIO_NL_MASK
    jz .swu_direct              ; SIO_NL_LF (default): zero translation!

    cmp eax, SIO_NL_NONE
    je .swu_nl_none
    cmp eax, SIO_NL_EMPTY
    je .swu_nl_empty
    cmp eax, SIO_NL_CR
    je .swu_nl_cr
    ; else SIO_NL_CRLF

.swu_nl_crlf:
    ; Count '\n' in input; if none, write directly!
    mov r12, [rbp - SWU_DATA]
    mov r13, [rbp - SWU_NBYTES]
    xor r14d, r14d              ; count of '\n'
    xor ecx, ecx
.swu_crlf_cnt:
    cmp rcx, r13
    jge .swu_crlf_cnt_done
    cmp byte [r12 + rcx], 10
    jne .swu_crlf_cnt_next
    inc r14
.swu_crlf_cnt_next:
    inc rcx
    jmp .swu_crlf_cnt
.swu_crlf_cnt_done:
    test r14, r14
    jz .swu_direct
    lea rdi, [r13 + r14]
    call ap_malloc
    mov [rbp - SWU_TMP], rax
    mov qword [rbp - SWU_ONHEAP], 1
    xor ecx, ecx
    xor edx, edx                ; dst idx
.swu_crlf_emit:
    cmp rcx, r13
    jge .swu_crlf_done
    mov r8b, [r12 + rcx]
    cmp r8b, 10
    jne .swu_crlf_lit
    mov byte [rax + rdx], 13
    mov byte [rax + rdx + 1], 10
    add rdx, 2
    inc rcx
    jmp .swu_crlf_emit
.swu_crlf_lit:
    mov [rax + rdx], r8b
    inc rdx
    inc rcx
    jmp .swu_crlf_emit
.swu_crlf_done:
    mov rdi, rbx
    mov rsi, rax
    mov rcx, [rbp - SWU_NCHARS]
    add rcx, r14                ; +1 char per '\n' -> '\r\n'
    call sio_write_bytes_raw
    jmp .swu_after_write

.swu_nl_cr:
    ; Replace '\n' with '\r'; if no '\n', write directly!
    mov rdi, [rbp - SWU_DATA]
    xor esi, esi
    mov rdx, [rbp - SWU_NBYTES]
    mov ecx, 10
    call sio_scan_byte
    cmp rax, -1
    je .swu_direct
    mov r13, [rbp - SWU_NBYTES]
    mov rdi, r13
    call ap_malloc
    mov [rbp - SWU_TMP], rax
    mov qword [rbp - SWU_ONHEAP], 1
    mov r12, [rbp - SWU_DATA]
    xor ecx, ecx
.swu_cr_emit:
    cmp rcx, r13
    jge .swu_cr_done
    mov r8b, [r12 + rcx]
    cmp r8b, 10
    jne .swu_cr_lit
    mov r8b, 13
.swu_cr_lit:
    mov [rax + rcx], r8b
    inc rcx
    jmp .swu_cr_emit
.swu_cr_done:
    mov rdi, rbx
    mov rsi, rax
    mov rdx, r13
    mov rcx, [rbp - SWU_NCHARS]
    call sio_write_bytes_raw
    jmp .swu_after_write

.swu_nl_empty:
    ; Universal newlines WITHOUT translation: scan and record seennl bits
    mov r12, [rbp - SWU_DATA]
    mov r13, [rbp - SWU_NBYTES]
    xor r14d, r14d              ; seennl mask
    xor ecx, ecx
.swu_emp_scan:
    cmp rcx, r13
    jge .swu_emp_done
    mov al, [r12 + rcx]
    cmp al, 10
    je .swu_emp_lf
    cmp al, 13
    je .swu_emp_cr
    inc rcx
    jmp .swu_emp_scan
.swu_emp_lf:
    or r14d, SIO_SEEN_LF
    inc rcx
    jmp .swu_emp_scan
.swu_emp_cr:
    lea r8, [rcx + 1]
    cmp r8, r13
    jge .swu_emp_cr_only
    cmp byte [r12 + r8], 10
    jne .swu_emp_cr_only
    or r14d, SIO_SEEN_CRLF
    add rcx, 2
    jmp .swu_emp_scan
.swu_emp_cr_only:
    or r14d, SIO_SEEN_CR
    inc rcx
    jmp .swu_emp_scan
.swu_emp_done:
    or [rbx + PyStringIOObject.sio_flags], r14
    jmp .swu_direct

.swu_nl_none:
    ; Universal newlines WITH translation (\r\n -> \n, \r -> \n) + seennl
    ; Fast check: scan for '\r' first. If absent, just check '\n' and write directly!
    mov rdi, [rbp - SWU_DATA]
    xor esi, esi
    mov rdx, [rbp - SWU_NBYTES]
    mov ecx, 13
    call sio_scan_byte
    cmp rax, -1
    jne .swu_none_has_cr
    mov rdi, [rbp - SWU_DATA]
    xor esi, esi
    mov rdx, [rbp - SWU_NBYTES]
    mov ecx, 10
    call sio_scan_byte
    cmp rax, -1
    je .swu_direct
    or qword [rbx + PyStringIOObject.sio_flags], SIO_SEEN_LF
    jmp .swu_direct

.swu_none_has_cr:
    mov r13, [rbp - SWU_NBYTES]
    mov rdi, r13
    call ap_malloc
    mov [rbp - SWU_TMP], rax
    mov qword [rbp - SWU_ONHEAP], 1
    mov r12, [rbp - SWU_DATA]
    xor r14d, r14d              ; seennl mask
    xor ecx, ecx                ; src idx
    xor edx, edx                ; dst idx
    xor r9d, r9d                ; crlf count (chars shrunk)
.swu_none_emit:
    cmp rcx, r13
    jge .swu_none_done
    mov r8b, [r12 + rcx]
    cmp r8b, 13
    je .swu_none_cr
    cmp r8b, 10
    jne .swu_none_lit
    or r14d, SIO_SEEN_LF
.swu_none_lit:
    mov [rax + rdx], r8b
    inc rdx
    inc rcx
    jmp .swu_none_emit
.swu_none_cr:
    mov byte [rax + rdx], 10
    inc rdx
    lea r10, [rcx + 1]
    cmp r10, r13
    jge .swu_none_cr_only
    cmp byte [r12 + r10], 10
    jne .swu_none_cr_only
    or r14d, SIO_SEEN_CRLF
    inc r9
    add rcx, 2
    jmp .swu_none_emit
.swu_none_cr_only:
    or r14d, SIO_SEEN_CR
    inc rcx
    jmp .swu_none_emit
.swu_none_done:
    or [rbx + PyStringIOObject.sio_flags], r14
    mov rdi, rbx
    mov rsi, rax
    mov rcx, [rbp - SWU_NCHARS]
    sub rcx, r9
    call sio_write_bytes_raw
    jmp .swu_after_write

.swu_direct:
    mov rdi, rbx
    mov rsi, [rbp - SWU_DATA]
    mov rdx, [rbp - SWU_NBYTES]
    mov rcx, [rbp - SWU_NCHARS]
    call sio_write_bytes_raw

.swu_after_write:
    mov r12, rax
    OBJ_UNLOCK rbx
    cmp qword [rbp - SWU_ONHEAP], 0
    je .swu_check_res
    mov rdi, [rbp - SWU_TMP]
    call ap_free
.swu_check_res:
    test r12, r12
    js .swu_oom
.swu_ok:
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.swu_unlock_closed:
    OBJ_UNLOCK rbx
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel sio_msg_closed]
    call set_exception
    jmp .swu_fail
.swu_oom:
    SET_EXC exc_MemoryError_type, ""
.swu_fail:
    mov rax, -1
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC stringio_write_utf8

;; ============================================================================
;; sio_readline_core(rdi = self, rsi = limit_cp) -> rax = owned PyStrObject* or 0
;; Fails: 0
;; limit_cp < 0 means unlimited.  Caller has validated self is open (we re-check
;; under OBJ_LOCK).
;; ============================================================================
SRL_SELF   equ 8
SRL_LIMIT  equ 16
SRL_END    equ 24
SRL_FRAME  equ 32               ; + 4 pushes = 64, 16-aligned
DEF_FUNC_LOCAL sio_readline_core, SRL_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov [rbp - SRL_SELF], rdi
    mov [rbp - SRL_LIMIT], rsi

    OBJ_LOCK rbx
    mov rax, [rbx + PyStringIOObject.sio_flags]
    and eax, (SIO_OK | SIO_CLOSED)
    cmp eax, SIO_OK
    jne .srl_unlock_not_open

    mov r12, [rbx + PyStringIOObject.sio_pos]
    mov r13, [rbx + PyStringIOObject.sio_chars]
    cmp r12, r13
    jae .srl_empty              ; at or past EOF
    mov rax, [rbp - SRL_LIMIT]
    test rax, rax
    jz .srl_empty

    ; Determine byte range [start_b, end_b) to search
    mov r14, [rbx + PyStringIOObject.sio_byte_pos] ; r14 = start_b
    mov r13, [rbx + PyStringIOObject.sio_bytes]    ; r13 = end_b (default EOF)
    test qword [rbx + PyStringIOObject.sio_flags], SIO_NONASCII
    jnz .srl_limit_utf8

    ; --- ASCII fast path: byte offset == codepoint offset ---
    mov rax, [rbp - SRL_LIMIT]
    test rax, rax
    js .srl_scan_mode
    lea r9, [r14 + rax]
    cmp r9, r13
    jge .srl_scan_mode
    mov r13, r9
    jmp .srl_scan_mode

.srl_limit_utf8:
    mov rax, [rbp - SRL_LIMIT]
    test rax, rax
    js .srl_scan_mode
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    mov rsi, r13
    mov rdx, r14
    mov rcx, rax
    call sio_utf8_advance_cp
    mov r13, rax

.srl_scan_mode:
    ; Dispatch by newline mode (bits 4..6 of sio_flags)
    ; r14 = start_b, r13 = end_b (callee-saved across sio_scan_byte!)
    mov [rbp - SRL_END], r13
    mov rax, [rbx + PyStringIOObject.sio_flags]
    and eax, SIO_NL_MASK
    cmp eax, SIO_NL_LF
    je .srl_find_lf
    cmp eax, SIO_NL_NONE
    je .srl_find_lf
    cmp eax, SIO_NL_EMPTY
    je .srl_find_universal
    cmp eax, SIO_NL_CR
    je .srl_find_cr
    ; else SIO_NL_CRLF

.srl_find_crlf:
    mov r12, r14                ; search cursor
.srl_crlf_loop:
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    mov rsi, r12
    mov rdx, r13
    mov ecx, 13
    call sio_scan_byte
    cmp rax, -1
    je .srl_stop_at_end
    lea r9, [rax + 1]
    cmp r9, r13
    jge .srl_stop_at_end
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    cmp byte [rdi + r9], 10
    je .srl_stop_crlf_hit
    mov r12, r9
    jmp .srl_crlf_loop
.srl_stop_crlf_hit:
    lea r13, [rax + 2]
    jmp .srl_slice

.srl_find_cr:
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    mov rsi, r14
    mov rdx, r13
    mov ecx, 13
    call sio_scan_byte
    cmp rax, -1
    je .srl_stop_at_end
    lea r13, [rax + 1]
    jmp .srl_slice

.srl_find_universal:
    ; Find earliest of '\n' and '\r' in [r14, r13)
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    mov rsi, r14
    mov rdx, r13
    mov ecx, 10
    call sio_scan_byte
    mov r12, rax                ; r12 = i_n (-1 if none)
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    mov rsi, r14
    mov rdx, r13
    mov ecx, 13
    call sio_scan_byte          ; rax = i_r (-1 if none)
    cmp rax, -1
    je .srl_univ_only_n
    cmp r12, -1
    je .srl_univ_r_wins
    cmp rax, r12
    jl .srl_univ_r_wins
.srl_univ_only_n:
    cmp r12, -1
    je .srl_stop_at_end
    lea r13, [r12 + 1]
    jmp .srl_slice
.srl_univ_r_wins:
    lea r9, [rax + 1]
    cmp r9, r13
    jge .srl_univ_r_1
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    cmp byte [rdi + r9], 10
    jne .srl_univ_r_1
    lea r13, [rax + 2]
    jmp .srl_slice
.srl_univ_r_1:
    mov r13, r9
    jmp .srl_slice

.srl_find_lf:
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    mov rsi, r14
    mov rdx, r13
    mov ecx, 10
    call sio_scan_byte
    cmp rax, -1
    je .srl_stop_at_end
    lea r13, [rax + 1]

.srl_stop_at_end:
.srl_slice:
    ; r14 = start_b, r13 = stop_b; len_b = r13 - r14
    mov r12, r13
    sub r12, r14                ; r12 = len_b
    test qword [rbx + PyStringIOObject.sio_flags], SIO_NONASCII
    jnz .srl_slice_utf8

    ; ASCII slice: cp_len == byte_len == r12
    mov [rbx + PyStringIOObject.sio_byte_pos], r13
    mov [rbx + PyStringIOObject.sio_pos], r13
    mov rdi, r12
    mov rsi, r12
    call str_alloc_bytes
    mov r13, rax
    lea rdi, [r13 + PyStrObject.data]
    mov rsi, [rbx + PyStringIOObject.sio_buf]
    add rsi, r14
    mov rdx, r12
    call ap_memcpy
    OBJ_UNLOCK rbx
    mov rax, r13
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.srl_slice_utf8:
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    add rdi, r14
    mov rsi, r12
    call sio_utf8_count_cp      ; rax = cp_len
    mov [rbx + PyStringIOObject.sio_byte_pos], r13
    add [rbx + PyStringIOObject.sio_pos], rax
    mov rdi, r12
    mov rsi, rax
    call str_alloc_bytes
    mov r13, rax
    lea rdi, [r13 + PyStrObject.data]
    mov rsi, [rbx + PyStringIOObject.sio_buf]
    add rsi, r14
    mov rdx, r12
    call ap_memcpy
    OBJ_UNLOCK rbx
    mov rax, r13
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.srl_empty:
    OBJ_UNLOCK rbx
    xor edi, edi
    xor esi, esi
    call str_alloc_bytes
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.srl_unlock_not_open:
    OBJ_UNLOCK rbx
    mov rdi, rbx
    call sio_check_open         ; err: sets ValueError
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sio_readline_core

;; ============================================================================
;; StringIO.__new__(cls, *args, **kwargs) -> uninitialized StringIO or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL stringio_new_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov qword [gs:ThreadState.kw_names_pending], 0
    test rsi, rsi
    jz .sn_argerr
    mov rbx, [rdi + ARG0]
    V_TEST_PTR rbx, rax
    ja .sn_badtype
    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rel type_type]
    call type_is_subtype
    test eax, eax
    jz .sn_badtype
    mov rdi, rbx
    mov rsi, [rel io_stringio_type]
    call type_is_subtype
    test eax, eax
    jz .sn_badtype
    mov rdi, rbx
    call instance_new
    ERR_NULL .sn_fail
    pop rbx
    leave
    ret
.sn_badtype:
    FAIL exc_TypeError_type, "StringIO.__new__(X): X is not a subtype of StringIO", .sn_fail
.sn_argerr:
    SET_EXC exc_TypeError_type, "StringIO.__new__(): not enough arguments"
.sn_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC stringio_new_fn

;; ============================================================================
;; sio_parse_newline(rdi = nl_val) -> rax = SIO_NL_* mode, or -1 on error
;; Fails: -1
;; Validates newline in (None, "", "\n", "\r", "\r\n").
;; ============================================================================
DEF_FUNC_LOCAL sio_parse_newline, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    IS_NONE rbx
    je .spn_none
    mov rdi, rbx
    call sio_is_str
    test eax, eax
    jz .spn_badtype
    mov rcx, [rbx + PyStrObject.ob_size]
    test rcx, rcx
    jz .spn_empty
    cmp rcx, 1
    je .spn_one
    cmp rcx, 2
    je .spn_two
    jmp .spn_badval
.spn_one:
    mov al, [rbx + PyStrObject.data]
    cmp al, 10
    je .spn_lf
    cmp al, 13
    je .spn_cr
    jmp .spn_badval
.spn_two:
    cmp byte [rbx + PyStrObject.data], 13
    jne .spn_badval
    cmp byte [rbx + PyStrObject.data + 1], 10
    jne .spn_badval
    mov eax, SIO_NL_CRLF
    pop rbx
    leave
    ret
.spn_none:
    mov eax, SIO_NL_NONE
    pop rbx
    leave
    ret
.spn_empty:
    mov eax, SIO_NL_EMPTY
    pop rbx
    leave
    ret
.spn_lf:
    mov eax, SIO_NL_LF
    pop rbx
    leave
    ret
.spn_cr:
    mov eax, SIO_NL_CR
    pop rbx
    leave
    ret
.spn_badtype:
    lea rdi, [rel sio_msg_nl_type]
    mov rsi, rbx
    xor edx, edx
    call sio_type_err_quoted    ; err: always sets TypeError
    mov rax, -1
    pop rbx
    leave
    ret
.spn_badval:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel sio_msg_bad_nl]
    call set_exception
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC sio_parse_newline

;; ============================================================================
;; StringIO.__init__(self, initial_value='', newline='\n') -> None or 0
;; Fails: 0
;; ============================================================================
SI_SELF     equ 8
SI_INITVAL  equ 16
SI_NEWLINE  equ 24
SI_NLMODE   equ 32
; math_bind_kw_named out slots (2 slots at ascending addresses: -56=init, -48=nl)
SI_KW_NL    equ 48
SI_KW_INIT  equ 56
SI_FRAME    equ 64              ; + 2 pushes = 80, 16-aligned
DEF_FUNC_LOCAL stringio_init_fn, SI_FRAME
    push rbx
    push r12
    test rsi, rsi
    jz .si_argerr
    mov rbx, [rdi + ARG0]
    mov [rbp - SI_SELF], rbx

    ; Defaults: initial_value = 0 (empty), newline = 0 (default "\n")
    mov qword [rbp - SI_INITVAL], 0
    mov qword [rbp - SI_NEWLINE], 0

    cmp qword [gs:ThreadState.kw_names_pending], 0
    jne .si_with_kw

    ; Positional-only fast path: nargs in {1, 2, 3}
    cmp rsi, 1
    je .si_have_args
    cmp rsi, 2
    je .si_pos2
    cmp rsi, 3
    je .si_pos3
    FAIL exc_TypeError_type, "StringIO() takes at most 2 positional arguments", .si_fail
.si_pos3:
    mov rax, [rdi + ARG2]
    mov [rbp - SI_NEWLINE], rax
.si_pos2:
    mov rax, [rdi + ARG1]
    mov [rbp - SI_INITVAL], rax
    jmp .si_have_args

.si_with_kw:
    mov qword [rbp - SI_KW_INIT], 0
    mov qword [rbp - SI_KW_NL], 0
    lea r12, [rdi + ARG1]
    mov rdi, r12
    dec rsi
    lea rdx, [rel sio_init_kwnames]
    lea rcx, [rbp - SI_KW_INIT]
    lea r8, [rel sio_kw_fn]
    call math_bind_kw_named
    ERR_M1 .si_fail
    ; rax = n_pos (excluding self)
    cmp rax, 2
    jg .si_too_many
    mov rcx, [rbp - SI_KW_INIT]
    mov [rbp - SI_INITVAL], rcx
    mov rcx, [rbp - SI_KW_NL]
    mov [rbp - SI_NEWLINE], rcx
    test rax, rax
    jz .si_have_args
    ; Positional arg 0 -> initial_value
    cmp qword [rbp - SI_INITVAL], 0
    jne .si_dup_init
    mov rcx, [r12 + ARG0]
    mov [rbp - SI_INITVAL], rcx
    cmp rax, 1
    je .si_have_args
    ; Positional arg 1 -> newline
    cmp qword [rbp - SI_NEWLINE], 0
    jne .si_dup_nl
    mov rcx, [r12 + ARG1]
    mov [rbp - SI_NEWLINE], rcx
    jmp .si_have_args
.si_dup_init:
    FAIL exc_TypeError_type, "argument for StringIO() given by name ('initial_value') and position (1)", .si_fail
.si_dup_nl:
    FAIL exc_TypeError_type, "argument for StringIO() given by name ('newline') and position (2)", .si_fail
.si_too_many:
    FAIL exc_TypeError_type, "StringIO() takes at most 2 positional arguments", .si_fail

.si_have_args:
    ; Validate newline (0 means default "\n" -> SIO_NL_LF)
    mov rdi, [rbp - SI_NEWLINE]
    test rdi, rdi
    jz .si_nl_default
    call sio_parse_newline
    ERR_M1 .si_fail
    mov [rbp - SI_NLMODE], rax
    jmp .si_check_initval
.si_nl_default:
    mov qword [rbp - SI_NLMODE], SIO_NL_LF

.si_check_initval:
    mov rdi, [rbp - SI_INITVAL]
    test rdi, rdi
    jz .si_reset_state
    IS_NONE rdi
    je .si_clear_initval
    call sio_is_str
    test eax, eax
    jz .si_bad_initval
    jmp .si_reset_state
.si_clear_initval:
    mov qword [rbp - SI_INITVAL], 0

.si_reset_state:
    ; Reset buffer and flags under lock
    OBJ_LOCK rbx
    mov qword [rbx + PyStringIOObject.sio_bytes], 0
    mov qword [rbx + PyStringIOObject.sio_chars], 0
    mov qword [rbx + PyStringIOObject.sio_pos], 0
    mov qword [rbx + PyStringIOObject.sio_byte_pos], 0
    mov rax, [rbp - SI_NLMODE]
    or rax, SIO_OK
    mov [rbx + PyStringIOObject.sio_flags], rax
    cmp qword [rbx + PyStringIOObject.sio_buf], 0
    jne .si_has_buf
    mov rdi, rbx
    mov esi, 64
    call sio_reserve
    test eax, eax
    jz .si_unlock_oom
.si_has_buf:
    OBJ_UNLOCK rbx

    ; Write initial_value if non-empty, then rewind cursor to 0
    mov rax, [rbp - SI_INITVAL]
    test rax, rax
    jz .si_done
    mov rdx, [rax + PyStrObject.ob_size]
    test rdx, rdx
    jz .si_done
    mov rdi, rbx
    lea rsi, [rax + PyStrObject.data]
    mov rcx, [rax + PyStrObject.ob_length]
    call stringio_write_utf8
    ERR_M1 .si_fail
    OBJ_LOCK rbx
    mov qword [rbx + PyStringIOObject.sio_pos], 0
    mov qword [rbx + PyStringIOObject.sio_byte_pos], 0
    OBJ_UNLOCK rbx

.si_done:
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.si_bad_initval:
    lea rdi, [rel sio_msg_init_type]
    mov rsi, [rbp - SI_INITVAL]
    xor edx, edx
    call sio_type_err_quoted    ; err: always sets TypeError
    jmp .si_fail
.si_unlock_oom:
    OBJ_UNLOCK rbx
    SET_EXC exc_MemoryError_type, ""
    jmp .si_fail
.si_argerr:
    SET_EXC exc_TypeError_type, "StringIO.__init__() missing self"
.si_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC stringio_init_fn

;; ============================================================================
;; StringIO.write(self, s) -> int (original codepoint count of s) or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL stringio_write_fn, 8 ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    NO_KEYWORDS_RET "write() takes no keyword arguments", .sw_fail
    cmp rsi, 2
    jne .sw_arity
    mov rbx, [rdi + ARG0]
    mov r12, [rdi + ARG1]

    ; Fast path: initialized, open, exact str, default newline="\n", append at EOF
    mov rax, [rbx + PyStringIOObject.sio_flags]
    cmp rax, SIO_OK
    jne .sw_slow
    V_TEST_PTR r12, rcx
    ja .sw_badtype
    mov rcx, [r12 + PyObject.ob_type]
    IS_TYPE rcx, str_type
    jne .sw_slow
    mov r13, [r12 + PyStrObject.ob_size]
    cmp r13, [r12 + PyStrObject.ob_length]
    jne .sw_slow                ; non-ASCII string -> general path
    test r13, r13
    jz .sw_ret_zero
    cmp byte [rel rt_threaded], 0
    jne .sw_slow                ; threaded -> lock via general path
    mov rax, [rbx + PyStringIOObject.sio_pos]
    mov rcx, [rbx + PyStringIOObject.sio_chars]
    cmp rax, rcx
    jne .sw_slow
    lea rdx, [rax + r13]
    cmp rdx, [rbx + PyStringIOObject.sio_cap]
    jg .sw_slow
    ; Ultra-fast inline ASCII append!
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    add rdi, rax
    lea rsi, [r12 + PyStrObject.data]
    cmp r13, 8
    ja .sw_fast_memcpy
    xor ecx, ecx
.sw_fast_tiny:
    cmp rcx, r13
    jge .sw_fast_done
    mov r8b, [rsi + rcx]
    mov [rdi + rcx], r8b
    inc rcx
    jmp .sw_fast_tiny
.sw_fast_memcpy:
    mov rdx, r13
    call ap_memcpy
    mov rax, [rbx + PyStringIOObject.sio_pos]
    lea rdx, [rax + r13]
.sw_fast_done:
    mov [rbx + PyStringIOObject.sio_bytes], rdx
    mov [rbx + PyStringIOObject.sio_chars], rdx
    mov [rbx + PyStringIOObject.sio_pos], rdx
    mov [rbx + PyStringIOObject.sio_byte_pos], rdx
    mov rax, r13
    V_PACK_I64 rax, rcx
    pop r13
    pop r12
    pop rbx
    leave
    ret

.sw_slow:
    ; Check order matching CPython: SIO_OK -> type(s) -> SIO_CLOSED
    mov rdi, rbx
    call sio_check_ok
    ERR_M1 .sw_fail
    mov rdi, r12
    call sio_is_str
    test eax, eax
    jz .sw_badtype
    mov rdi, rbx
    lea rsi, [r12 + PyStrObject.data]
    mov rdx, [r12 + PyStrObject.ob_size]
    mov rcx, [r12 + PyStrObject.ob_length]
    call stringio_write_utf8
    ERR_M1 .sw_fail
    mov rax, [r12 + PyStrObject.ob_length]
    V_PACK_I64 rax, rcx
    pop r13
    pop r12
    pop rbx
    leave
    ret
.sw_ret_zero:
    mov rax, V_INT(0)
    pop r13
    pop r12
    pop rbx
    leave
    ret
.sw_badtype:
    lea rdi, [rel sio_msg_str_prefix]
    mov rsi, r12
    mov edx, 1
    call sio_type_err_quoted    ; err: always sets TypeError
    jmp .sw_fail
.sw_arity:
    SET_EXC exc_TypeError_type, "StringIO.write() takes exactly one argument"
.sw_fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC stringio_write_fn

;; ============================================================================
;; StringIO.getvalue(self) -> str or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL stringio_getvalue_fn, 16 ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    NO_KEYWORDS_RET "getvalue() takes no keyword arguments", .sgv_fail
    cmp rsi, 1
    jne .sgv_arity
    mov rbx, [rdi + ARG0]
    mov rdi, rbx
    call sio_check_open
    ERR_M1 .sgv_fail

    OBJ_LOCK rbx
    mov rax, [rbx + PyStringIOObject.sio_flags]
    and eax, (SIO_OK | SIO_CLOSED)
    cmp eax, SIO_OK
    jne .sgv_unlock_closed
    mov rdi, [rbx + PyStringIOObject.sio_bytes]
    mov rsi, [rbx + PyStringIOObject.sio_chars]
    call str_alloc_bytes
    mov r12, rax
    mov rdx, [rbx + PyStringIOObject.sio_bytes]
    test rdx, rdx
    jz .sgv_unlock_ok
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, [rbx + PyStringIOObject.sio_buf]
    call ap_memcpy
.sgv_unlock_ok:
    OBJ_UNLOCK rbx
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.sgv_unlock_closed:
    OBJ_UNLOCK rbx
    mov rdi, rbx
    call sio_check_open         ; err: sets ValueError
    jmp .sgv_fail
.sgv_arity:
    SET_EXC exc_TypeError_type, "getvalue() takes no arguments"
.sgv_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC stringio_getvalue_fn

;; ============================================================================
;; StringIO.read(self, size=-1) -> str or 0
;; Fails: 0
;; ============================================================================
SRD_SIZE  equ 8
SRD_FRAME equ 8                 ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL stringio_read_fn, SRD_FRAME
    push rbx
    push r12
    push r13
    NO_KEYWORDS_RET "read() takes no keyword arguments", .srd_fail
    cmp rsi, 1
    jl .srd_arity
    cmp rsi, 2
    jg .srd_arity
    mov rbx, [rdi + ARG0]
    mov qword [rbp - SRD_SIZE], -1
    cmp rsi, 2
    jne .srd_check
    mov rdi, [rdi + ARG1]
    call sio_parse_size_or_none ; err: -2 + pending checked below
    cmp rax, -2
    jne .srd_have_size
    cmp qword [gs:ThreadState.current_exception], 0
    jne .srd_fail
.srd_have_size:
    mov [rbp - SRD_SIZE], rax

.srd_check:
    mov rdi, rbx
    call sio_check_open
    ERR_M1 .srd_fail

    OBJ_LOCK rbx
    mov rax, [rbx + PyStringIOObject.sio_flags]
    and eax, (SIO_OK | SIO_CLOSED)
    cmp eax, SIO_OK
    jne .srd_unlock_closed

    mov r8, [rbx + PyStringIOObject.sio_pos]
    mov r9, [rbx + PyStringIOObject.sio_chars]
    cmp r8, r9
    jae .srd_empty
    mov rcx, r9
    sub rcx, r8                 ; rcx = avail codepoints
    mov rax, [rbp - SRD_SIZE]
    test rax, rax
    js .srd_take_all
    cmp rax, rcx
    jge .srd_take_all
    mov rcx, rax                ; rcx = cp_to_read
.srd_take_all:
    test rcx, rcx
    jz .srd_empty

    mov r12, [rbx + PyStringIOObject.sio_byte_pos] ; start_b
    test qword [rbx + PyStringIOObject.sio_flags], SIO_NONASCII
    jnz .srd_utf8

    ; ASCII fast path: rcx bytes == rcx codepoints
    lea rax, [r12 + rcx]
    mov [rbx + PyStringIOObject.sio_byte_pos], rax
    mov [rbx + PyStringIOObject.sio_pos], rax
    mov rdi, rcx
    mov rsi, rcx
    mov r13, rcx
    call str_alloc_bytes
    mov r8, rax
    lea rdi, [r8 + PyStrObject.data]
    mov rsi, [rbx + PyStringIOObject.sio_buf]
    add rsi, r12
    mov rdx, r13
    mov r13, r8
    call ap_memcpy
    OBJ_UNLOCK rbx
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    leave
    ret

.srd_utf8:
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    mov rsi, [rbx + PyStringIOObject.sio_bytes]
    mov rdx, r12
    ; rcx = cp_to_read
    call sio_utf8_advance_cp    ; rax = end_b, rdx = actual_cp
    mov [rbx + PyStringIOObject.sio_byte_pos], rax
    add [rbx + PyStringIOObject.sio_pos], rdx
    sub rax, r12                ; rax = byte_len
    mov rdi, rax
    mov rsi, rdx
    mov r13, rax                ; save byte_len
    call str_alloc_bytes
    mov r8, rax
    lea rdi, [r8 + PyStrObject.data]
    mov rsi, [rbx + PyStringIOObject.sio_buf]
    add rsi, r12
    mov rdx, r13
    mov r13, r8
    call ap_memcpy
    OBJ_UNLOCK rbx
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    leave
    ret

.srd_empty:
    OBJ_UNLOCK rbx
    xor edi, edi
    xor esi, esi
    call str_alloc_bytes
    pop r13
    pop r12
    pop rbx
    leave
    ret
.srd_unlock_closed:
    OBJ_UNLOCK rbx
    mov rdi, rbx
    call sio_check_open         ; err: sets ValueError
    jmp .srd_fail
.srd_arity:
    SET_EXC exc_TypeError_type, "read() takes at most 1 argument"
.srd_fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC stringio_read_fn

;; ============================================================================
;; StringIO.readline(self, size=-1) -> str or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL stringio_readline_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "readline() takes no keyword arguments", .srlf_fail
    cmp rsi, 1
    jl .srlf_arity
    cmp rsi, 2
    jg .srlf_arity
    mov rbx, [rdi + ARG0]
    mov rax, -1
    cmp rsi, 2
    jne .srlf_go
    mov rdi, [rdi + ARG1]
    call sio_parse_size_or_none ; err: -2 + pending checked below
    cmp rax, -2
    jne .srlf_go
    cmp qword [gs:ThreadState.current_exception], 0
    jne .srlf_fail
.srlf_go:
    mov rdi, rbx
    mov rsi, rax
    call sio_readline_core
    ERR_NULL .srlf_fail
    pop rbx
    leave
    ret
.srlf_arity:
    SET_EXC exc_TypeError_type, "readline() takes at most 1 argument"
.srlf_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC stringio_readline_fn

;; ============================================================================
;; StringIO.tell(self) -> int or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL stringio_tell_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "tell() takes no keyword arguments", .st_fail
    cmp rsi, 1
    jne .st_arity
    mov rbx, [rdi + ARG0]
    mov rdi, rbx
    call sio_check_open
    ERR_M1 .st_fail
    OBJ_LOCK rbx
    mov rax, [rbx + PyStringIOObject.sio_flags]
    and eax, (SIO_OK | SIO_CLOSED)
    cmp eax, SIO_OK
    jne .st_unlock_closed
    mov rax, [rbx + PyStringIOObject.sio_pos]
    OBJ_UNLOCK rbx
    V_PACK_I64 rax, rcx
    pop rbx
    leave
    ret
.st_unlock_closed:
    OBJ_UNLOCK rbx
    mov rdi, rbx
    call sio_check_open         ; err: sets ValueError
    jmp .st_fail
.st_arity:
    SET_EXC exc_TypeError_type, "tell() takes no arguments"
.st_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC stringio_tell_fn

;; ============================================================================
;; StringIO.seek(self, pos, whence=0) -> int or 0
;; Fails: 0
;; ============================================================================
SSK_POS    equ 8
SSK_WHENCE equ 16
SSK_FRAME  equ 16               ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL stringio_seek_fn, SSK_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "seek() takes no keyword arguments", .ssk_fail
    cmp rsi, 2
    jl .ssk_arity
    cmp rsi, 3
    jg .ssk_arity
    mov rbx, [rdi + ARG0]
    mov r12, rdi
    mov [rbp - SSK_WHENCE], rsi ; temporarily save nargs

    mov rdi, [r12 + ARG1]
    call obj_as_index
    ERR_M1 .ssk_fail
    mov [rbp - SSK_POS], rax

    cmp qword [rbp - SSK_WHENCE], 3
    jne .ssk_def_whence
    mov rdi, [r12 + ARG2]
    call obj_as_index
    ERR_M1 .ssk_fail
    mov [rbp - SSK_WHENCE], rax
    jmp .ssk_check
.ssk_def_whence:
    mov qword [rbp - SSK_WHENCE], 0

.ssk_check:
    mov rdi, rbx
    call sio_check_open
    ERR_M1 .ssk_fail

    mov rcx, [rbp - SSK_WHENCE]
    test rcx, rcx
    jz .ssk_w0
    cmp rcx, 1
    je .ssk_w12
    cmp rcx, 2
    je .ssk_w12
    ; Invalid whence
    TS_LEA rdi, ts_errbuf
    lea rsi, [rel io_msg_whence]
    mov edx, 120
    call io_copy_bounded
    mov rdi, rax
    mov rsi, [rbp - SSK_WHENCE]
    call io_append_i64
    ; Find end of string and append ", should be 0, 1 or 2)"
    TS_LEA rdi, ts_errbuf
.ssk_find_nul:
    cmp byte [rdi], 0
    je .ssk_append_w2
    inc rdi
    jmp .ssk_find_nul
.ssk_append_w2:
    lea rsi, [rel io_msg_whence2]
    mov edx, 64
    call io_copy_bounded
    lea rdi, [rel exc_ValueError_type]
    TS_LEA rsi, ts_errbuf
    call set_exception
    jmp .ssk_fail

.ssk_w0:
    mov rax, [rbp - SSK_POS]
    test rax, rax
    jns .ssk_apply
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel io_msg_negseek]
    mov rdx, rax
    call io_set_number          ; err: always sets ValueError
    jmp .ssk_fail

.ssk_w12:
    cmp qword [rbp - SSK_POS], 0
    je .ssk_apply
    lea rdi, [rel exc_OSError_type]
    lea rsi, [rel sio_msg_nonzero_seek]
    call set_exception
    jmp .ssk_fail

.ssk_apply:
    OBJ_LOCK rbx
    mov rax, [rbx + PyStringIOObject.sio_flags]
    and eax, (SIO_OK | SIO_CLOSED)
    cmp eax, SIO_OK
    jne .ssk_unlock_closed
    mov rcx, [rbp - SSK_WHENCE]
    cmp rcx, 1
    je .ssk_cur
    cmp rcx, 2
    je .ssk_end
    mov rax, [rbp - SSK_POS]
    mov [rbx + PyStringIOObject.sio_pos], rax
    mov rdi, rbx
    call sio_sync_byte_pos
    mov rax, [rbx + PyStringIOObject.sio_pos]
    jmp .ssk_done
.ssk_cur:
    mov rax, [rbx + PyStringIOObject.sio_pos]
    jmp .ssk_done
.ssk_end:
    mov rax, [rbx + PyStringIOObject.sio_chars]
    mov [rbx + PyStringIOObject.sio_pos], rax
    mov rcx, [rbx + PyStringIOObject.sio_bytes]
    mov [rbx + PyStringIOObject.sio_byte_pos], rcx
.ssk_done:
    OBJ_UNLOCK rbx
    V_PACK_I64 rax, rcx
    pop r12
    pop rbx
    leave
    ret
.ssk_unlock_closed:
    OBJ_UNLOCK rbx
    mov rdi, rbx
    call sio_check_open         ; err: sets ValueError
    jmp .ssk_fail
.ssk_arity:
    SET_EXC exc_TypeError_type, "seek() takes 1 or 2 arguments"
.ssk_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC stringio_seek_fn

;; ============================================================================
;; StringIO.truncate(self, pos=None) -> int or 0
;; Fails: 0
;; ============================================================================
STR_SIZE  equ 8
STR_HAS   equ 16
STR_FRAME equ 16                ; + 1 push = 24? No: + 1 push = 24 -> use 24!
; Align: 24 + 1 push (rbx) = 32, 16-aligned
STR_FRAME_A equ 24
DEF_FUNC_LOCAL stringio_truncate_fn, STR_FRAME_A
    push rbx
    NO_KEYWORDS_RET "truncate() takes no keyword arguments", .str_fail
    cmp rsi, 1
    jl .str_arity
    cmp rsi, 2
    jg .str_arity
    mov rbx, [rdi + ARG0]
    mov qword [rbp - STR_HAS], 0
    cmp rsi, 2
    jne .str_check
    mov rax, [rdi + ARG1]
    IS_NONE rax
    je .str_check
    mov rdi, rax
    call obj_as_index
    ERR_M1 .str_fail
    test rax, rax
    js .str_neg
    mov [rbp - STR_SIZE], rax
    mov qword [rbp - STR_HAS], 1

.str_check:
    mov rdi, rbx
    call sio_check_open
    ERR_M1 .str_fail

    OBJ_LOCK rbx
    mov rax, [rbx + PyStringIOObject.sio_flags]
    and eax, (SIO_OK | SIO_CLOSED)
    cmp eax, SIO_OK
    jne .str_unlock_closed
    cmp qword [rbp - STR_HAS], 0
    jne .str_have_size
    mov rax, [rbx + PyStringIOObject.sio_pos]
    mov [rbp - STR_SIZE], rax
.str_have_size:
    mov rax, [rbp - STR_SIZE]
    cmp rax, [rbx + PyStringIOObject.sio_chars]
    jge .str_done
    ; Shrink to rax codepoints
    test rax, rax
    jz .str_zero
    test qword [rbx + PyStringIOObject.sio_flags], SIO_NONASCII
    jnz .str_shrink_utf8
    mov [rbx + PyStringIOObject.sio_bytes], rax
    mov [rbx + PyStringIOObject.sio_chars], rax
    cmp [rbx + PyStringIOObject.sio_byte_pos], rax
    jle .str_done
    mov [rbx + PyStringIOObject.sio_byte_pos], rax
    jmp .str_done
.str_shrink_utf8:
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    mov rsi, [rbx + PyStringIOObject.sio_bytes]
    xor edx, edx
    mov rcx, rax
    call sio_utf8_advance_cp    ; rax = new_bytes, rdx = new_chars
    mov [rbx + PyStringIOObject.sio_bytes], rax
    mov [rbx + PyStringIOObject.sio_chars], rdx
    cmp [rbx + PyStringIOObject.sio_byte_pos], rax
    jle .str_done
    mov [rbx + PyStringIOObject.sio_byte_pos], rax
    jmp .str_done
.str_zero:
    mov qword [rbx + PyStringIOObject.sio_bytes], 0
    mov qword [rbx + PyStringIOObject.sio_chars], 0
    mov qword [rbx + PyStringIOObject.sio_byte_pos], 0
    and qword [rbx + PyStringIOObject.sio_flags], ~SIO_NONASCII
.str_done:
    OBJ_UNLOCK rbx
    mov rax, [rbp - STR_SIZE]
    V_PACK_I64 rax, rcx
    pop rbx
    leave
    ret
.str_neg:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel io_msg_negsize]
    mov rdx, rax
    call io_set_number          ; err: always sets ValueError
    jmp .str_fail
.str_unlock_closed:
    OBJ_UNLOCK rbx
    mov rdi, rbx
    call sio_check_open         ; err: sets ValueError
    jmp .str_fail
.str_arity:
    SET_EXC exc_TypeError_type, "truncate() takes at most 1 argument"
.str_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC stringio_truncate_fn

;; ============================================================================
;; StringIO.close(self) -> None or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL stringio_close_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "close() takes no keyword arguments", .sc_fail
    cmp rsi, 1
    jne .sc_arity
    mov rbx, [rdi + ARG0]
    OBJ_LOCK rbx
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    mov qword [rbx + PyStringIOObject.sio_buf], 0
    mov qword [rbx + PyStringIOObject.sio_bytes], 0
    mov qword [rbx + PyStringIOObject.sio_cap], 0
    mov qword [rbx + PyStringIOObject.sio_chars], 0
    mov qword [rbx + PyStringIOObject.sio_byte_pos], 0
    or qword [rbx + PyStringIOObject.sio_flags], SIO_CLOSED
    OBJ_UNLOCK rbx
    test rdi, rdi
    jz .sc_done
    call ap_free
.sc_done:
    RET_NONE
    pop rbx
    leave
    ret
.sc_arity:
    SET_EXC exc_TypeError_type, "close() takes no arguments"
.sc_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC stringio_close_fn

;; ============================================================================
;; StringIO.flush(self) -> None or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL stringio_flush_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "flush() takes no keyword arguments", .sf_fail
    cmp rsi, 1
    jne .sf_arity
    mov rdi, [rdi + ARG0]
    call sio_check_open
    ERR_M1 .sf_fail
    RET_NONE
    pop rbx
    leave
    ret
.sf_arity:
    SET_EXC exc_TypeError_type, "flush() takes no arguments"
.sf_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC stringio_flush_fn

;; ============================================================================
;; StringIO.readable / writable / seekable -> True or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL stringio_true_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "method takes no keyword arguments", .strue_fail
    cmp rsi, 1
    jne .strue_arity
    mov rdi, [rdi + ARG0]
    call sio_check_open
    ERR_M1 .strue_fail
    RET_TRUE
    pop rbx
    leave
    ret
.strue_arity:
    SET_EXC exc_TypeError_type, "method takes no arguments"
.strue_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC stringio_true_fn

;; ============================================================================
;; StringIO.closed property getter -> bool or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL stringio_closed_get_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi + ARG0]
    mov rdi, rbx
    call sio_check_ok
    ERR_M1 .scg_fail
    test qword [rbx + PyStringIOObject.sio_flags], SIO_CLOSED
    jnz .scg_true
    RET_FALSE
    pop rbx
    leave
    ret
.scg_true:
    RET_TRUE
    pop rbx
    leave
    ret
.scg_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC stringio_closed_get_fn

;; ============================================================================
;; StringIO.line_buffering property getter -> False or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL stringio_line_buffering_get_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rdi, [rdi + ARG0]
    call sio_check_open
    ERR_M1 .slbg_fail
    RET_FALSE
    pop rbx
    leave
    ret
.slbg_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC stringio_line_buffering_get_fn

;; ============================================================================
;; StringIO.newlines property getter -> None / str / tuple or 0
;; Fails: 0
;; Maps seennl (0..7):
;;   0 -> None, 1 -> "\n", 2 -> "\r", 3 -> ("\r", "\n"),
;;   4 -> "\r\n", 5 -> ("\n", "\r\n"), 6 -> ("\r", "\r\n"),
;;   7 -> ("\r", "\n", "\r\n")
;; ============================================================================
SNL_TUP   equ 8
SNL_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL stringio_newlines_get_fn, SNL_FRAME
    push rbx
    mov rbx, [rdi + ARG0]
    mov rdi, rbx
    call sio_check_open
    ERR_M1 .snl_fail
    mov rax, [rbx + PyStringIOObject.sio_flags]
    mov rcx, rax
    and ecx, SIO_NL_MASK
    cmp ecx, SIO_NL_NONE
    je .snl_universal
    cmp ecx, SIO_NL_EMPTY
    je .snl_universal
    RET_NONE
    pop rbx
    leave
    ret
.snl_universal:
    shr rax, SIO_SEEN_SHIFT
    and eax, 7
    jz .snl_none
    cmp eax, 1
    je .snl_lf
    cmp eax, 2
    je .snl_cr
    cmp eax, 4
    je .snl_crlf
    cmp eax, 3
    je .snl_cr_lf
    cmp eax, 5
    je .snl_lf_crlf
    cmp eax, 6
    je .snl_cr_crlf
    ; eax == 7: ("\r", "\n", "\r\n")
    mov edi, 3
    call tuple_new
    mov [rbp - SNL_TUP], rax
    lea rdi, [rel sio_nl_cr_s]
    call str_from_cstr_heap
    mov rcx, [rbp - SNL_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx], rax
    lea rdi, [rel sio_nl_lf_s]
    call str_from_cstr_heap
    mov rcx, [rbp - SNL_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx + 8], rax
    lea rdi, [rel sio_nl_crlf_s]
    call str_from_cstr_heap
    mov rcx, [rbp - SNL_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx + 16], rax
    mov rax, [rbp - SNL_TUP]
    pop rbx
    leave
    ret
.snl_cr_lf:
    mov edi, 2
    call tuple_new
    mov [rbp - SNL_TUP], rax
    lea rdi, [rel sio_nl_cr_s]
    call str_from_cstr_heap
    mov rcx, [rbp - SNL_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx], rax
    lea rdi, [rel sio_nl_lf_s]
    call str_from_cstr_heap
    mov rcx, [rbp - SNL_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx + 8], rax
    mov rax, [rbp - SNL_TUP]
    pop rbx
    leave
    ret
.snl_lf_crlf:
    mov edi, 2
    call tuple_new
    mov [rbp - SNL_TUP], rax
    lea rdi, [rel sio_nl_lf_s]
    call str_from_cstr_heap
    mov rcx, [rbp - SNL_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx], rax
    lea rdi, [rel sio_nl_crlf_s]
    call str_from_cstr_heap
    mov rcx, [rbp - SNL_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx + 8], rax
    mov rax, [rbp - SNL_TUP]
    pop rbx
    leave
    ret
.snl_cr_crlf:
    mov edi, 2
    call tuple_new
    mov [rbp - SNL_TUP], rax
    lea rdi, [rel sio_nl_cr_s]
    call str_from_cstr_heap
    mov rcx, [rbp - SNL_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx], rax
    lea rdi, [rel sio_nl_crlf_s]
    call str_from_cstr_heap
    mov rcx, [rbp - SNL_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx + 8], rax
    mov rax, [rbp - SNL_TUP]
    pop rbx
    leave
    ret
.snl_lf:
    lea rdi, [rel sio_nl_lf_s]
    call str_from_cstr_heap
    pop rbx
    leave
    ret
.snl_cr:
    lea rdi, [rel sio_nl_cr_s]
    call str_from_cstr_heap
    pop rbx
    leave
    ret
.snl_crlf:
    lea rdi, [rel sio_nl_crlf_s]
    call str_from_cstr_heap
    pop rbx
    leave
    ret
.snl_none:
    RET_NONE
    pop rbx
    leave
    ret
.snl_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC stringio_newlines_get_fn

;; ============================================================================
;; stringio_tp_iter(rdi = self) -> rax = owned self, or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL stringio_tp_iter, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call sio_check_open
    ERR_M1 .sti_fail
    INCREF rbx
    mov rax, rbx
    pop rbx
    leave
    ret
.sti_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC stringio_tp_iter

;; ============================================================================
;; StringIO.__iter__(self) -> self or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL stringio_iter_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "__iter__() takes no keyword arguments", .sii_fail
    cmp rsi, 1
    jne .sii_arity
    mov rdi, [rdi + ARG0]
    call stringio_tp_iter
    ERR_NULL .sii_fail
    pop rbx
    leave
    ret
.sii_arity:
    SET_EXC exc_TypeError_type, "__iter__() takes no arguments"
.sii_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC stringio_iter_fn

;; ============================================================================
;; stringio_tp_iternext(rdi = self) -> rax = owned str, or 0 (EOF or error)
;; Fails: 0?
;; Direct tp_iternext slot called by FOR_ITER with zero Python overhead.
;; Subclasses delegate to self.readline() so overrides are respected.
;; ============================================================================
DEF_FUNC_LOCAL stringio_tp_iternext, 8 ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi

    ; Ultra-fast path: exact StringIO, open, ASCII, default newline="\n" or None,
    ; single-threaded, not at EOF!
    mov rax, [rbx + PyObject.ob_type]
    cmp rax, [rel io_stringio_type]
    jne .sitn_subclass
    cmp byte [rel rt_threaded], 0
    jne .sitn_general
    mov rax, [rbx + PyStringIOObject.sio_flags]
    mov rcx, rax
    and ecx, (SIO_OK | SIO_CLOSED | SIO_NONASCII)
    cmp ecx, SIO_OK
    jne .sitn_general
    and eax, SIO_NL_MASK
    cmp eax, SIO_NL_NONE
    ja .sitn_general            ; only LF (0) or NONE (0x10) split on '\n'

    mov r12, [rbx + PyStringIOObject.sio_byte_pos]
    mov r13, [rbx + PyStringIOObject.sio_bytes]
    cmp r12, r13
    jae .sitn_eof               ; clean exhaustion: return 0 with no exc!

    mov rdi, [rbx + PyStringIOObject.sio_buf]
    mov rsi, r12
    mov rdx, r13
    mov ecx, 10
    call sio_scan_byte
    cmp rax, -1
    je .sitn_to_end
    lea r13, [rax + 1]
.sitn_to_end:
    mov [rbx + PyStringIOObject.sio_byte_pos], r13
    mov [rbx + PyStringIOObject.sio_pos], r13
    sub r13, r12                ; len
    mov rdi, r13
    mov rsi, r13
    call str_alloc_bytes
    mov r8, rax
    lea rdi, [r8 + PyStrObject.data]
    mov rsi, [rbx + PyStringIOObject.sio_buf]
    add rsi, r12
    mov rdx, r13
    mov r13, r8
    call ap_memcpy
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    leave
    ret

.sitn_general:
    mov rdi, rbx
    mov rsi, -1
    call sio_readline_core
    ERR_NULL .sitn_fail
    cmp qword [rax + PyStrObject.ob_size], 0
    je .sitn_drop_eof
    pop r13
    pop r12
    pop rbx
    leave
    ret
.sitn_drop_eof:
    mov rdi, rax
    call obj_decref
.sitn_eof:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret

.sitn_subclass:
    mov rdi, rbx
    call sio_check_open
    ERR_M1 .sitn_fail
    mov rdi, rbx
    lea rsi, [rel sio_n_readline]
    call dunder_call_1
    ERR_NULL .sitn_fail
    mov r12, rax
    mov rdi, r12
    call sio_is_str
    test eax, eax
    jz .sitn_bad_sub_ret
    cmp qword [r12 + PyStrObject.ob_size], 0
    je .sitn_sub_eof
    mov rax, r12
    pop r13
    pop r12
    pop rbx
    leave
    ret
.sitn_sub_eof:
    mov rdi, r12
    call obj_decref
    jmp .sitn_eof
.sitn_bad_sub_ret:
    mov rdi, r12
    DECREF_V rdi, rcx
    lea rdi, [rel exc_OSError_type]
    lea rsi, [rel sio_msg_readline_ret]
    call set_exception
.sitn_fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC stringio_tp_iternext

;; ============================================================================
;; StringIO.__next__(self) -> str or 0 (raises StopIteration on EOF)
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL stringio_next_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "__next__() takes no keyword arguments", .snx_fail
    cmp rsi, 1
    jne .snx_arity
    mov rdi, [rdi + ARG0]
    call stringio_tp_iternext
    ERR_PENDING .snx_fail
    test rax, rax
    jz .snx_stop
    pop rbx
    leave
    ret
.snx_stop:
    SET_EXC exc_StopIteration_type, ""
    jmp .snx_fail
.snx_arity:
    SET_EXC exc_TypeError_type, "__next__() takes no arguments"
.snx_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC stringio_next_fn

;; ============================================================================
;; StringIO.__getstate__(self) -> (str, newline, pos, dict_or_None) or 0
;; Fails: 0
;; ============================================================================
SGS_SELF  equ 8
SGS_VAL   equ 16
SGS_NL    equ 24
SGS_POS   equ 32
SGS_DICT  equ 40
SGS_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL stringio_getstate_fn, SGS_FRAME
    push rbx
    NO_KEYWORDS_RET "__getstate__() takes no keyword arguments", .sgs_fail
    cmp rsi, 1
    jne .sgs_arity
    mov rbx, [rdi + ARG0]
    mov [rbp - SGS_SELF], rbx
    mov rdi, rbx
    call sio_check_open
    ERR_M1 .sgs_fail

    OBJ_LOCK rbx
    mov rax, [rbx + PyStringIOObject.sio_flags]
    and eax, (SIO_OK | SIO_CLOSED)
    cmp eax, SIO_OK
    jne .sgs_unlock_closed
    mov rcx, [rbx + PyStringIOObject.sio_pos]
    mov [rbp - SGS_POS], rcx
    mov rcx, [rbx + PyStringIOObject.sio_flags]
    and ecx, SIO_NL_MASK
    mov [rbp - SGS_NL], rcx     ; temporarily hold nl_mode
    mov rdi, [rbx + PyStringIOObject.sio_bytes]
    mov rsi, [rbx + PyStringIOObject.sio_chars]
    call str_alloc_bytes
    mov [rbp - SGS_VAL], rax
    mov rdx, [rbx + PyStringIOObject.sio_bytes]
    test rdx, rdx
    jz .sgs_unlock
    lea rdi, [rax + PyStrObject.data]
    mov rsi, [rbx + PyStringIOObject.sio_buf]
    call ap_memcpy
.sgs_unlock:
    OBJ_UNLOCK rbx

    ; Convert nl_mode to Python object (None / "" / "\n" / "\r" / "\r\n")
    mov rax, [rbp - SGS_NL]
    cmp eax, SIO_NL_NONE
    je .sgs_nl_none
    cmp eax, SIO_NL_EMPTY
    je .sgs_nl_empty
    cmp eax, SIO_NL_CR
    je .sgs_nl_cr
    cmp eax, SIO_NL_CRLF
    je .sgs_nl_crlf
    lea rdi, [rel sio_nl_lf_s]
    call str_from_cstr_heap
    jmp .sgs_have_nl
.sgs_nl_empty:
    lea rdi, [rel sio_nl_empty_s]
    call str_from_cstr_heap
    jmp .sgs_have_nl
.sgs_nl_cr:
    lea rdi, [rel sio_nl_cr_s]
    call str_from_cstr_heap
    jmp .sgs_have_nl
.sgs_nl_crlf:
    lea rdi, [rel sio_nl_crlf_s]
    call str_from_cstr_heap
    jmp .sgs_have_nl
.sgs_nl_none:
    LOAD_NONE rax
    INCREF rax
.sgs_have_nl:
    mov [rbp - SGS_NL], rax

    ; Copy inst_dict if non-empty, else None
    mov rdi, [rbx + PyStringIOObject.inst_dict]
    test rdi, rdi
    jz .sgs_none_dict
    cmp qword [rdi + PyDictObject.ob_size], 0
    je .sgs_none_dict
    call dict_copy_shallow
    ERR_NULL .sgs_drop_val_nl
    mov [rbp - SGS_DICT], rax
    jmp .sgs_build
.sgs_none_dict:
    LOAD_NONE rax
    INCREF rax
    mov [rbp - SGS_DICT], rax

.sgs_build:
    mov edi, 4
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - SGS_VAL]
    mov [rcx], rdx
    mov rdx, [rbp - SGS_NL]
    mov [rcx + 8], rdx
    mov rdx, [rbp - SGS_POS]
    V_PACK_I64 rdx, r8
    mov [rcx + 16], rdx
    mov rdx, [rbp - SGS_DICT]
    mov [rcx + 24], rdx
    pop rbx
    leave
    ret
.sgs_unlock_closed:
    OBJ_UNLOCK rbx
    mov rdi, rbx
    call sio_check_open         ; err: sets ValueError
    jmp .sgs_fail
.sgs_drop_val_nl:
    mov rdi, [rbp - SGS_NL]
    DECREF_V rdi, rcx
    mov rdi, [rbp - SGS_VAL]
    call obj_decref
    jmp .sgs_fail
.sgs_arity:
    SET_EXC exc_TypeError_type, "__getstate__() takes no arguments"
.sgs_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC stringio_getstate_fn

;; ============================================================================
;; StringIO.__setstate__(self, state) -> None or 0
;; Fails: 0
;; ============================================================================
SSS_SELF   equ 8
SSS_STATE  equ 16
SSS_INIT   equ 24
SSS_POS    equ 32
SSS_DICT   equ 40
SSS_ARGS   equ 64               ; 3-slot argv (24 bytes at -64..-40)
SSS_FRAME  equ 72               ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL stringio_setstate_fn, SSS_FRAME
    push rbx
    NO_KEYWORDS_RET "__setstate__() takes no keyword arguments", .sss_fail
    cmp rsi, 2
    jne .sss_arity
    mov rbx, [rdi + ARG0]
    mov [rbp - SSS_SELF], rbx
    mov rcx, [rdi + ARG1]
    mov [rbp - SSS_STATE], rcx

    ; Check not closed (uninitialized IS allowed, matching CPython!)
    test qword [rbx + PyStringIOObject.sio_flags], SIO_CLOSED
    jnz .sss_closed

    ; Validate state is tuple of len >= 4
    V_TEST_PTR rcx, rax
    ja .sss_bad_tuple
    mov rdi, [rcx + PyObject.ob_type]
    IS_TYPE rdi, tuple_type
    je .sss_tuple_ok
    lea rsi, [rel tuple_type]
    call type_is_subtype
    test eax, eax
    jz .sss_bad_tuple
    mov rcx, [rbp - SSS_STATE]
.sss_tuple_ok:
    cmp qword [rcx + PyTupleObject.ob_size], 4
    jl .sss_bad_tuple

    ; Call stringio_init_fn(self, state[0], state[1]) to validate and track seennl
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov rax, [rdx]
    mov [rbp - SSS_INIT], rax
    mov [rbp - SSS_ARGS], rbx
    mov [rbp - SSS_ARGS + 8], rax
    mov rax, [rdx + 8]
    mov [rbp - SSS_ARGS + 16], rax
    lea rdi, [rbp - SSS_ARGS]
    mov esi, 3
    call stringio_init_fn
    ERR_NULL .sss_fail
    mov rdi, rax
    DECREF_V rdi, rcx

    ; Replace buffer RAW with state[0] if it is a str (avoid double-translation)
    mov rcx, [rbp - SSS_INIT]
    IS_NONE rcx
    je .sss_check_pos
    OBJ_LOCK rbx
    mov rdx, [rcx + PyStrObject.ob_size]
    mov rdi, rbx
    mov rsi, rdx
    call sio_reserve
    test eax, eax
    jz .sss_unlock_oom
    mov rcx, [rbp - SSS_INIT]
    mov rdx, [rcx + PyStrObject.ob_size]
    mov r8, [rcx + PyStrObject.ob_length]
    mov [rbx + PyStringIOObject.sio_bytes], rdx
    mov [rbx + PyStringIOObject.sio_chars], r8
    and qword [rbx + PyStringIOObject.sio_flags], ~SIO_NONASCII
    cmp rdx, r8
    je .sss_raw_copy
    or qword [rbx + PyStringIOObject.sio_flags], SIO_NONASCII
.sss_raw_copy:
    test rdx, rdx
    jz .sss_raw_done
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    lea rsi, [rcx + PyStrObject.data]
    call ap_memcpy
.sss_raw_done:
    OBJ_UNLOCK rbx

.sss_check_pos:
    mov rcx, [rbp - SSS_STATE]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov rdi, [rdx + 16]         ; state[2]
    call int_is_integer
    test eax, eax
    jz .sss_bad_pos
    mov rcx, [rbp - SSS_STATE]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov rdi, [rdx + 16]
    call obj_as_index
    ERR_M1 .sss_fail
    test rax, rax
    js .sss_neg_pos
    mov [rbp - SSS_POS], rax

    ; Validate state[3]: None or dict
    mov rcx, [rbp - SSS_STATE]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov r8, [rdx + 24]
    mov [rbp - SSS_DICT], r8
    IS_NONE r8
    je .sss_apply_pos
    V_TEST_PTR r8, rax
    ja .sss_bad_dict
    mov rdi, [r8 + PyObject.ob_type]
    IS_TYPE rdi, dict_type
    je .sss_apply_pos
    lea rsi, [rel dict_type]
    call type_is_subtype
    test eax, eax
    jz .sss_bad_dict

.sss_apply_pos:
    OBJ_LOCK rbx
    mov rax, [rbp - SSS_POS]
    mov [rbx + PyStringIOObject.sio_pos], rax
    mov rdi, rbx
    call sio_sync_byte_pos
    OBJ_UNLOCK rbx

    ; Apply state[3] dict if not None
    mov r8, [rbp - SSS_DICT]
    IS_NONE r8
    je .sss_ok
    mov rax, [rbx + PyStringIOObject.inst_dict]
    test rax, rax
    jnz .sss_upd_dict
    call dict_new
    mov [rbx + PyStringIOObject.inst_dict], rax
.sss_upd_dict:
    mov [rbp - SSS_ARGS], rax
    mov r8, [rbp - SSS_DICT]
    mov [rbp - SSS_ARGS + 8], r8
    lea rdi, [rbp - SSS_ARGS]
    mov esi, 2
    call dict_method_update
    ERR_NULL .sss_fail
    mov rdi, rax
    call obj_decref

.sss_ok:
    RET_NONE
    pop rbx
    leave
    ret
.sss_unlock_oom:
    OBJ_UNLOCK rbx
    SET_EXC exc_MemoryError_type, ""
    jmp .sss_fail
.sss_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel sio_msg_closed]
    call set_exception
    jmp .sss_fail
.sss_bad_tuple:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel sio_msg_setstate_t]
    call set_exception
    jmp .sss_fail
.sss_bad_pos:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel sio_msg_setstate_p]
    call set_exception
    jmp .sss_fail
.sss_neg_pos:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel sio_msg_neg_pos]
    call set_exception
    jmp .sss_fail
.sss_bad_dict:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel sio_msg_setstate_d]
    call set_exception
    jmp .sss_fail
.sss_arity:
    SET_EXC exc_TypeError_type, "__setstate__() takes exactly one argument"
.sss_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC stringio_setstate_fn

;; ============================================================================
;; stringio_traverse(rdi = self, r14 = visitproc) -> rax = 0
;; ============================================================================
DEF_FUNC_LOCAL stringio_traverse, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyStringIOObject.inst_dict]
    call gc_visit_inst_dict
    mov rax, [rbx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .sit_done
    VISIT_PTR rax
.sit_done:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC stringio_traverse

;; ============================================================================
;; stringio_clear(rdi = self) -> rax = 0
;; ============================================================================
DEF_FUNC_LOCAL stringio_clear, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyStringIOObject.inst_dict]
    test rdi, rdi
    jz .sic_done
    mov qword [rbx + PyStringIOObject.inst_dict], 0
    call obj_decref
.sic_done:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC stringio_clear

;; ============================================================================
;; stringio_dealloc(rdi = self) -> void
;; ============================================================================
DEF_FUNC_LOCAL stringio_dealloc, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyStringIOObject.sio_buf]
    test rdi, rdi
    jz .sd_zero
    call ap_free
.sd_zero:
    mov qword [rbx + PyStringIOObject.sio_buf], 0
    mov qword [rbx + PyStringIOObject.sio_bytes], 0
    mov qword [rbx + PyStringIOObject.sio_cap], 0
    mov qword [rbx + PyStringIOObject.sio_chars], 0
    mov qword [rbx + PyStringIOObject.sio_pos], 0
    mov qword [rbx + PyStringIOObject.sio_byte_pos], 0
    mov qword [rbx + PyStringIOObject.sio_flags], 0
    mov rdi, rbx
    pop rbx
    leave
    jmp [rel stringio_base_dealloc]
END_FUNC stringio_dealloc

;; ============================================================================
;; io_make_stringio(rdi = _TextIOBase) -> rax = the StringIO type
;; ============================================================================
MSI_BASES equ 8
MSI_NS    equ 16
MSI_NAME  equ 24
MSI_MOD   equ 32
MSI_ATTR  equ 40
MSI_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC io_make_stringio, MSI_FRAME
    push rbx
    call io_bases1
    mov [rbp - MSI_BASES], rax

    call dict_new
    mov rbx, rax
    mov [rbp - MSI_NS], rax

    mov rdi, rbx
    lea rsi, [rel stringio_new_fn]
    call dict_add_new
    IO_METHOD_KW im_n_init,        stringio_init_fn
    IO_METHOD im_n_read,           stringio_read_fn
    IO_METHOD sio_n_readline,      stringio_readline_fn
    IO_METHOD im_n_write,          stringio_write_fn
    IO_METHOD sio_n_getvalue,      stringio_getvalue_fn
    IO_METHOD im_n_tell,           stringio_tell_fn
    IO_METHOD im_n_seek,           stringio_seek_fn
    IO_METHOD im_n_truncate,       stringio_truncate_fn
    IO_METHOD im_n_close,          stringio_close_fn
    IO_METHOD im_n_flush,          stringio_flush_fn
    IO_METHOD im_n_readable,       stringio_true_fn
    IO_METHOD im_n_writable,       stringio_true_fn
    IO_METHOD im_n_seekable,       stringio_true_fn
    IO_METHOD sio_n_iter,          stringio_iter_fn
    IO_METHOD sio_n_next,          stringio_next_fn
    IO_METHOD sio_n_getstate,      stringio_getstate_fn
    IO_METHOD sio_n_setstate,      stringio_setstate_fn
    IO_PROPERTY im_a_closed,       stringio_closed_get_fn
    IO_PROPERTY sio_a_line_buffering, stringio_line_buffering_get_fn
    IO_PROPERTY sio_a_newlines,    stringio_newlines_get_fn

    lea rdi, [rel im_n_module]
    call str_from_cstr_heap
    mov [rbp - MSI_MOD], rax
    lea rdi, [rel im_modattr]
    call str_from_cstr_heap
    mov [rbp - MSI_ATTR], rax
    mov rdi, rbx
    mov rsi, [rbp - MSI_MOD]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - MSI_ATTR]
    call obj_decref
    mov rdi, [rbp - MSI_MOD]
    call obj_decref

    lea rdi, [rel sio_a_doc]
    call str_from_cstr_heap
    mov [rbp - MSI_MOD], rax
    lea rdi, [rel sio_doc_str]
    call str_from_cstr_heap
    mov [rbp - MSI_ATTR], rax
    mov rdi, rbx
    mov rsi, [rbp - MSI_MOD]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - MSI_ATTR]
    call obj_decref
    mov rdi, [rbp - MSI_MOD]
    call obj_decref

    lea rdi, [rel im_n_StringIO]
    call str_from_cstr_heap
    mov [rbp - MSI_NAME], rax
    mov rdi, rax
    mov rsi, [rbp - MSI_BASES]
    mov rdx, [rbp - MSI_NS]
    call type_from_parts
    mov rbx, rax
    mov rdi, rbx
    call type_stamp_methods
    mov rdi, rbx
    extern type_name_module
    call type_name_module
    mov rdi, [rbp - MSI_NAME]
    call obj_decref
    mov rdi, [rbp - MSI_BASES]
    call obj_decref

    mov qword [rbx + PyTypeObject.tp_basicsize], PyStringIOObject_size
    mov [rel io_stringio_type], rbx
    mov rax, [rbx + PyTypeObject.tp_dealloc]
    mov [rel stringio_base_dealloc], rax
    lea rax, [rel stringio_dealloc]
    mov [rbx + PyTypeObject.tp_dealloc], rax
    lea rax, [rel stringio_traverse]
    mov [rbx + PyTypeObject.tp_traverse], rax
    lea rax, [rel stringio_clear]
    mov [rbx + PyTypeObject.tp_clear], rax
    lea rax, [rel stringio_tp_iter]
    mov [rbx + PyTypeObject.tp_iter], rax
    lea rax, [rel stringio_tp_iternext]
    mov [rbx + PyTypeObject.tp_iternext], rax

    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC io_make_stringio
