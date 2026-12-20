; io_text_codec.asm - _io.IncrementalNewlineDecoder and fast text codec helpers
;
; Implements the native IncrementalNewlineDecoder heaptype plus the fast native
; UTF-8 / ASCII / Latin-1 streaming decoder, newline translator, encoding
; classifier, and SSE2 byte/UTF-8 helpers shared with io_text.asm.

%include "macros.inc"
%include "object.inc"
%include "io.inc"

; --- from io.asm / io_buffered.asm ---
extern dict_set_str
extern io_add_method
extern io_add_property
extern im_modattr
extern im_n_module
extern im_n_init
extern buf_call_method_0
extern buf_call_method_1
extern buf_call_method_2

; --- runtime / objects ---
extern ap_malloc
extern ap_free
extern ap_memcpy
extern dict_add_new
extern dict_new
extern instance_new
extern obj_decref
extern obj_is_true
extern obj_as_index
extern str_alloc_bytes
extern str_from_cstr_heap
extern str_type
extern bytes_from_data
extern bytes_new
extern bytes_utf8_check
extern bytes_latin1_to_str
extern _bytes_decode_impl
extern bool_true
extern bool_false
extern exc_TypeError_type
extern exc_ValueError_type
extern set_exception
extern tuple_new
extern tuple_type
extern type_from_parts
extern type_is_subtype
extern type_stamp_methods
extern type_type
extern gc_visit_inst_dict
extern math_bind_kw_named
extern dict_add_builtin_func_kw

global io_make_nldecoder
global io_nldecoder_type
global tw_newlines_from_mask
global tw_classify_encoding
global tw_fast_decode_bytes
global tw_scan_byte
global tw_utf8_count_cp
global tw_utf8_advance_cp

section .rodata

im_n_NLDecoder:         db "IncrementalNewlineDecoder", 0
nld_n_decode:           db "decode", 0
nld_n_getstate:         db "getstate", 0
nld_n_setstate:         db "setstate", 0
nld_n_reset:            db "reset", 0
nld_a_newlines:         db "newlines", 0
nld_a_errors:           db "errors", 0
nld_a_doc:              db "__doc__", 0
nld_doc_str:            db "IncrementalNewlineDecoder(decoder, translate, errors='strict')", 10, "--", 10, 10, "Codec used when reading a file in universal newlines mode.", 0

nld_kw_decoder:         db "decoder", 0
nld_kw_translate:       db "translate", 0
nld_kw_errors:          db "errors", 0
nld_kw_init_fn:         db "IncrementalNewlineDecoder", 0
align 8
nld_init_kwnames:
    dq nld_kw_decoder
    dq nld_kw_translate
    dq nld_kw_errors
    dq 0

nld_kw_input:           db "input", 0
nld_kw_final:           db "final", 0
nld_kw_dec_fn:          db "decode", 0
align 8
nld_dec_kwnames:
    dq nld_kw_input
    dq nld_kw_final
    dq 0

nld_str_strict:         db "strict", 0
nld_str_utf8:           db "utf-8", 0
nld_str_ascii:          db "ascii", 0
nld_nl_lf:              db 10, 0
nld_nl_cr:              db 13, 0
nld_nl_crlf:            db 13, 10, 0

; Normalized encoding alias tables (lowercase, '_' mapped to '-')
enc_u8_1:               db "utf-8", 0
enc_u8_2:               db "utf8", 0
enc_u8_3:               db "u8", 0
enc_u8_4:               db "utf", 0
enc_u8_6:               db "cp65001", 0
enc_asc_1:              db "ascii", 0
enc_asc_2:              db "us-ascii", 0
enc_asc_3:              db "646", 0
enc_asc_4:              db "ansi-x3.4-1968", 0
enc_l1_1:               db "latin-1", 0
enc_l1_2:               db "latin1", 0
enc_l1_3:               db "iso-8859-1", 0
enc_l1_4:               db "iso8859-1", 0
enc_l1_5:               db "8859", 0
enc_l1_6:               db "cp819", 0
enc_l1_7:               db "latin", 0
enc_l1_8:               db "l1", 0
align 8
enc_utf8_names:
    dq enc_u8_1, enc_u8_2, enc_u8_3, enc_u8_4, enc_u8_6, 0
enc_ascii_names:
    dq enc_asc_1, enc_asc_2, enc_asc_3, enc_asc_4, 0
enc_latin1_names:
    dq enc_l1_1, enc_l1_2, enc_l1_3, enc_l1_4, enc_l1_5, enc_l1_6, enc_l1_7, enc_l1_8, 0

section .data
align 8
io_nldecoder_type:      dq 0
nld_base_dealloc:       dq 0

section .text

;; ============================================================================
;; tw_scan_byte(rdi = buf, rsi = start, rdx = end, ecx = needle)
;;   -> rax = first index in [start, end) matching cl, or -1
;; SSE2 pcmpeqb + pmovmskb + tzcnt for >= 16 bytes, scalar tail.
;; ============================================================================
DEF_FUNC_BARE tw_scan_byte
    mov r8, rsi
    lea r9, [r8 + 16]
    cmp r9, rdx
    ja .tsb_scalar
    movd xmm1, ecx
    punpcklbw xmm1, xmm1
    punpcklwd xmm1, xmm1
    pshufd xmm1, xmm1, 0
.tsb_vec:
    movdqu xmm0, [rdi + r8]
    pcmpeqb xmm0, xmm1
    pmovmskb eax, xmm0
    test eax, eax
    jnz .tsb_vec_hit
    add r8, 16
    lea r9, [r8 + 16]
    cmp r9, rdx
    jbe .tsb_vec
.tsb_scalar:
    cmp r8, rdx
    jge .tsb_none
    cmp byte [rdi + r8], cl
    je .tsb_hit
    inc r8
    jmp .tsb_scalar
.tsb_vec_hit:
    tzcnt eax, eax
    add rax, r8
    ret
.tsb_hit:
    mov rax, r8
    ret
.tsb_none:
    mov rax, -1
    ret
END_FUNC tw_scan_byte

;; ============================================================================
;; tw_utf8_count_cp(rdi = buf, rsi = nbytes) -> rax = codepoint count
;; ============================================================================
DEF_FUNC_BARE tw_utf8_count_cp
    xor eax, eax
    xor ecx, ecx
.tucc_loop:
    cmp rcx, rsi
    jge .tucc_done
    movzx edx, byte [rdi + rcx]
    and edx, 0xc0
    cmp edx, 0x80
    je .tucc_next
    inc rax
.tucc_next:
    inc rcx
    jmp .tucc_loop
.tucc_done:
    ret
END_FUNC tw_utf8_count_cp

;; ============================================================================
;; tw_utf8_advance_cp(rdi = buf, rsi = total_bytes, rdx = start_byte,
;;                    rcx = max_cp) -> rax = end_byte, rdx = cp_advanced
;; ============================================================================
DEF_FUNC_BARE tw_utf8_advance_cp
    mov r8, rdx
    xor r9d, r9d
.tuac_loop:
    cmp r9, rcx
    jge .tuac_done
    cmp r8, rsi
    jge .tuac_done
    movzx eax, byte [rdi + r8]
    inc r9
    cmp al, 0x80
    jb .tuac_1
    cmp al, 0xe0
    jb .tuac_2
    cmp al, 0xf0
    jb .tuac_3
    add r8, 4
    jmp .tuac_loop
.tuac_1:
    inc r8
    jmp .tuac_loop
.tuac_2:
    add r8, 2
    jmp .tuac_loop
.tuac_3:
    add r8, 3
    jmp .tuac_loop
.tuac_done:
    cmp r8, rsi
    jle .tuac_ret
    mov r8, rsi
.tuac_ret:
    mov rax, r8
    mov rdx, r9
    ret
END_FUNC tw_utf8_advance_cp

;; ============================================================================
;; tw_newlines_from_mask(edi = mask 0..7) -> rax = owned None / str / tuple
;; Maps 0->None, 1->"\n", 2->"\r", 3->("\r","\n"), 4->"\r\n",
;;      5->("\n","\r\n"), 6->("\r","\r\n"), 7->("\r","\n","\r\n").
;; ============================================================================
TNM_TUP   equ 8
TNM_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC tw_newlines_from_mask, TNM_FRAME
    push rbx
    and edi, 7
    jz .tnm_none
    cmp edi, 1
    je .tnm_lf
    cmp edi, 2
    je .tnm_cr
    cmp edi, 4
    je .tnm_crlf
    cmp edi, 3
    je .tnm_cr_lf
    cmp edi, 5
    je .tnm_lf_crlf
    cmp edi, 6
    je .tnm_cr_crlf
    ; edi == 7: ("\r", "\n", "\r\n")
    mov edi, 3
    call tuple_new
    mov [rbp - TNM_TUP], rax
    lea rdi, [rel nld_nl_cr]
    call str_from_cstr_heap
    mov rcx, [rbp - TNM_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx], rax
    lea rdi, [rel nld_nl_lf]
    call str_from_cstr_heap
    mov rcx, [rbp - TNM_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx + 8], rax
    lea rdi, [rel nld_nl_crlf]
    call str_from_cstr_heap
    mov rcx, [rbp - TNM_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx + 16], rax
    mov rax, [rbp - TNM_TUP]
    pop rbx
    leave
    ret
.tnm_cr_lf:
    mov edi, 2
    call tuple_new
    mov [rbp - TNM_TUP], rax
    lea rdi, [rel nld_nl_cr]
    call str_from_cstr_heap
    mov rcx, [rbp - TNM_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx], rax
    lea rdi, [rel nld_nl_lf]
    call str_from_cstr_heap
    mov rcx, [rbp - TNM_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx + 8], rax
    mov rax, [rbp - TNM_TUP]
    pop rbx
    leave
    ret
.tnm_lf_crlf:
    mov edi, 2
    call tuple_new
    mov [rbp - TNM_TUP], rax
    lea rdi, [rel nld_nl_lf]
    call str_from_cstr_heap
    mov rcx, [rbp - TNM_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx], rax
    lea rdi, [rel nld_nl_crlf]
    call str_from_cstr_heap
    mov rcx, [rbp - TNM_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx + 8], rax
    mov rax, [rbp - TNM_TUP]
    pop rbx
    leave
    ret
.tnm_cr_crlf:
    mov edi, 2
    call tuple_new
    mov [rbp - TNM_TUP], rax
    lea rdi, [rel nld_nl_cr]
    call str_from_cstr_heap
    mov rcx, [rbp - TNM_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx], rax
    lea rdi, [rel nld_nl_crlf]
    call str_from_cstr_heap
    mov rcx, [rbp - TNM_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx + 8], rax
    mov rax, [rbp - TNM_TUP]
    pop rbx
    leave
    ret
.tnm_lf:
    lea rdi, [rel nld_nl_lf]
    call str_from_cstr_heap
    pop rbx
    leave
    ret
.tnm_cr:
    lea rdi, [rel nld_nl_cr]
    call str_from_cstr_heap
    pop rbx
    leave
    ret
.tnm_crlf:
    lea rdi, [rel nld_nl_crlf]
    call str_from_cstr_heap
    pop rbx
    leave
    ret
.tnm_none:
    RET_NONE
    pop rbx
    leave
    ret
END_FUNC tw_newlines_from_mask

;; ============================================================================
;; tw_match_norm_table(rdi = norm cstr, rsi = null-terminated ptr table)
;;   -> eax = 1 if matched, 0 otherwise
;; ============================================================================
DEF_FUNC_BARE_LOCAL tw_match_norm_table
.tmnt_next:
    mov rdx, [rsi]
    test rdx, rdx
    jz .tmnt_no
    xor ecx, ecx
.tmnt_cmp:
    mov al, [rdi + rcx]
    cmp al, [rdx + rcx]
    jne .tmnt_mismatch
    test al, al
    jz .tmnt_yes
    inc rcx
    jmp .tmnt_cmp
.tmnt_mismatch:
    add rsi, 8
    jmp .tmnt_next
.tmnt_yes:
    mov eax, 1
    ret
.tmnt_no:
    xor eax, eax
    ret
END_FUNC tw_match_norm_table

;; ============================================================================
;; tw_classify_encoding(rdi = PyStrObject*) -> eax = TW_ENC_* (0..3)
;; Normalizes ASCII letters to lowercase and '_' to '-' into a 32-byte stack
;; buffer and probes the utf-8 / ascii / latin-1 alias tables.
;; ============================================================================
TCE_BUF   equ 32
TCE_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC tw_classify_encoding, TCE_FRAME
    mov rcx, [rdi + PyStrObject.ob_size]
    test rcx, rcx
    jz .tce_custom
    cmp rcx, 31
    ja .tce_custom
    lea rsi, [rdi + PyStrObject.data]
    lea rdi, [rbp - TCE_BUF]
    xor edx, edx
.tce_norm:
    cmp rdx, rcx
    jge .tce_norm_done
    mov al, [rsi + rdx]
    cmp al, 'A'
    jb .tce_not_upper
    cmp al, 'Z'
    ja .tce_not_upper
    add al, 32
.tce_not_upper:
    cmp al, '_'
    jne .tce_store
    mov al, '-'
.tce_store:
    mov [rdi + rdx], al
    inc rdx
    jmp .tce_norm
.tce_norm_done:
    mov byte [rdi + rcx], 0

    lea rsi, [rel enc_utf8_names]
    call tw_match_norm_table
    test eax, eax
    jnz .tce_utf8
    lea rdi, [rbp - TCE_BUF]
    lea rsi, [rel enc_ascii_names]
    call tw_match_norm_table
    test eax, eax
    jnz .tce_ascii
    lea rdi, [rbp - TCE_BUF]
    lea rsi, [rel enc_latin1_names]
    call tw_match_norm_table
    test eax, eax
    jnz .tce_latin1
.tce_custom:
    xor eax, eax
    leave
    ret
.tce_utf8:
    mov eax, TW_ENC_UTF8
    leave
    ret
.tce_ascii:
    mov eax, TW_ENC_ASCII
    leave
    ret
.tce_latin1:
    mov eax, TW_ENC_LATIN1
    leave
    ret
END_FUNC tw_classify_encoding

;; ============================================================================
;; nld_apply_newlines(rdi = data_ptr, rsi = nbytes, rdx = nchars,
;;                    ecx = translate, r8 = pendingcr_ptr, r9 = seennl_ptr,
;;                    [rbp+16] = final) -> rax = owned PyStrObject*
;; Applies universal newline detection/translation and pending '\r' handling to
;; a valid UTF-8 byte buffer, returning a freshly built PyStrObject*.
;; Fast path: if pendingcr==0 and no '\r' in data, checks '\n' with SSE2 and
;; allocates str_alloc_bytes(nbytes, nchars) in a single copy!
;; ============================================================================
NAN_ARG7   equ 16               ; 7th arg (final) passed on stack above saved rbp+rip
NAN_DATA   equ 8
NAN_NBYTES equ 16
NAN_NCHARS equ 24
NAN_TRANS  equ 32
NAN_P_PCR  equ 40
NAN_P_SEEN equ 48
NAN_FINAL  equ 56
NAN_TMP    equ 64
NAN_FRAME  equ 64               ; + 4 pushes = 96, 16-aligned
DEF_FUNC_LOCAL nld_apply_newlines, NAN_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov [rbp - NAN_DATA], rdi
    mov [rbp - NAN_NBYTES], rsi
    mov [rbp - NAN_NCHARS], rdx
    mov [rbp - NAN_TRANS], rcx
    mov [rbp - NAN_P_PCR], r8
    mov [rbp - NAN_P_SEEN], r9
    mov rax, [rbp + NAN_ARG7]   ; 7th arg (final) passed on stack
    mov [rbp - NAN_FINAL], rax

    ; Fast path: no pendingcr and no '\r' in input!
    cmp dword [r8], 0
    jne .nan_slow
    test rsi, rsi
    jz .nan_empty
    mov rdi, [rbp - NAN_DATA]
    xor esi, esi
    mov rdx, [rbp - NAN_NBYTES]
    mov ecx, 13
    call tw_scan_byte
    cmp rax, -1
    jne .nan_slow

    ; No '\r' at all! Check if '\n' present for seennl |= 1
    mov rdi, [rbp - NAN_DATA]
    xor esi, esi
    mov rdx, [rbp - NAN_NBYTES]
    mov ecx, 10
    call tw_scan_byte
    cmp rax, -1
    je .nan_fast_alloc
    mov r9, [rbp - NAN_P_SEEN]
    or dword [r9], 1
.nan_fast_alloc:
    mov rdi, [rbp - NAN_NBYTES]
    mov rsi, [rbp - NAN_NCHARS]
    call str_alloc_bytes
    mov rbx, rax
    lea rdi, [rbx + PyStrObject.data]
    mov rsi, [rbp - NAN_DATA]
    mov rdx, [rbp - NAN_NBYTES]
    call ap_memcpy
    mov rax, rbx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.nan_empty:
    xor edi, edi
    xor esi, esi
    call str_alloc_bytes
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.nan_slow:
    ; General path: prepend pending '\r' if (pendingcr && (nbytes > 0 || final)),
    ; hold back trailing '\r' if (!final), track seennl, and translate if flag set.
    mov r12, [rbp - NAN_NBYTES]
    mov r8, [rbp - NAN_P_PCR]
    xor r13d, r13d              ; r13 = prepend_cr (0 or 1)
    cmp dword [r8], 0
    je .nan_s_no_pre
    test r12, r12
    jnz .nan_s_do_pre
    cmp qword [rbp - NAN_FINAL], 0
    je .nan_empty               ; empty non-final with pendingcr stays pending
.nan_s_do_pre:
    mov r13d, 1
    mov dword [r8], 0
.nan_s_no_pre:
    ; Allocate staging buffer of size (r12 + r13)
    lea rdi, [r12 + r13]
    test rdi, rdi
    jz .nan_empty
    call ap_malloc
    mov [rbp - NAN_TMP], rax
    mov rbx, rax                ; rbx = input staging buf (len = r14)
    lea r14, [r12 + r13]        ; r14 = total input bytes
    xor edx, edx
    test r13d, r13d
    jz .nan_s_copy_in
    mov byte [rbx], 13
    mov edx, 1
.nan_s_copy_in:
    test r12, r12
    jz .nan_s_check_trail
    lea rdi, [rbx + rdx]
    mov rsi, [rbp - NAN_DATA]
    mov rdx, r12
    call ap_memcpy
.nan_s_check_trail:
    ; Hold back trailing '\r' if not final
    cmp qword [rbp - NAN_FINAL], 0
    jne .nan_s_scan
    test r14, r14
    jz .nan_s_scan
    cmp byte [rbx + r14 - 1], 13
    jne .nan_s_scan
    dec r14
    mov r8, [rbp - NAN_P_PCR]
    mov dword [r8], 1
    test r14, r14
    jz .nan_s_free_empty

.nan_s_scan:
    ; Single pass over rbx[0..r14): update seennl, optionally translate in-place!
    ; Note: translation only shrinks or keeps length (never grows: \r\n->\n, \r->\n).
    mov r9, [rbp - NAN_P_SEEN]
    mov r10d, [r9]              ; r10d = seennl accumulator
    mov r11, [rbp - NAN_TRANS]
    xor ecx, ecx                ; src idx
    xor edx, edx                ; dst idx
    xor r8d, r8d                ; crlf_shrunk count
.nan_s_loop:
    cmp rcx, r14
    jge .nan_s_loop_done
    mov al, [rbx + rcx]
    cmp al, 13
    je .nan_s_cr
    cmp al, 10
    jne .nan_s_lit
    or r10d, 1                  ; LF
.nan_s_lit:
    mov [rbx + rdx], al
    inc rdx
    inc rcx
    jmp .nan_s_loop
.nan_s_cr:
    lea rsi, [rcx + 1]
    cmp rsi, r14
    jge .nan_s_cr_only
    cmp byte [rbx + rsi], 10
    jne .nan_s_cr_only
    ; Found "\r\n"
    or r10d, 4                  ; CRLF
    test r11, r11
    jz .nan_s_keep_crlf
    mov byte [rbx + rdx], 10
    inc rdx
    inc r8
    add rcx, 2
    jmp .nan_s_loop
.nan_s_keep_crlf:
    mov byte [rbx + rdx], 13
    mov byte [rbx + rdx + 1], 10
    add rdx, 2
    add rcx, 2
    jmp .nan_s_loop
.nan_s_cr_only:
    or r10d, 2                  ; CR
    test r11, r11
    jz .nan_s_keep_cr
    mov byte [rbx + rdx], 10
    inc rdx
    inc rcx
    jmp .nan_s_loop
.nan_s_keep_cr:
    mov byte [rbx + rdx], 13
    inc rdx
    inc rcx
    jmp .nan_s_loop

.nan_s_loop_done:
    mov [r9], r10d
    ; rdx = final byte length; compute final codepoint count
    ; orig_cp = nchars + prepend_cr - (held_back_cr) - crlf_shrunk
    ; Simply: if input was ASCII (nbytes == nchars), final cp == rdx!
    mov rax, [rbp - NAN_NBYTES]
    cmp rax, [rbp - NAN_NCHARS]
    je .nan_s_ascii_out
    mov rdi, rbx
    mov rsi, rdx
    push rdx
    sub rsp, 8
    call tw_utf8_count_cp
    add rsp, 8
    pop rdx
    mov rsi, rax
    jmp .nan_s_build_str
.nan_s_ascii_out:
    mov rsi, rdx
.nan_s_build_str:
    mov r14, rdx
    mov rdi, rdx
    call str_alloc_bytes
    mov r12, rax
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, rbx
    mov rdx, r14
    call ap_memcpy
    mov rdi, rbx
    call ap_free
    mov rax, r12
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.nan_s_free_empty:
    mov rdi, rbx
    call ap_free
    jmp .nan_empty
END_FUNC nld_apply_newlines

;; ============================================================================
;; tw_fast_decode_bytes(rdi = PyTextIOWrapperObject*, rsi = raw_ptr,
;;                      rdx = raw_len, ecx = final) -> rax = owned str or 0
;; Fails: 0
;; Fast native streaming decoder for utf-8 / ascii / latin-1 with strict errors
;; and inline universal newline handling.
;; ============================================================================
TFD_SELF   equ 8
TFD_RAW    equ 16
TFD_LEN    equ 24
TFD_FINAL  equ 32
TFD_COMB   equ 40               ; malloc'd combined buffer if carry > 0
TFD_PCR    equ 48               ; dword temp for pendingcr
TFD_SEEN   equ 52               ; dword temp for seennl
TFD_FRAME  equ 56               ; + 3 pushes = 80, 16-aligned
DEF_FUNC tw_fast_decode_bytes, TFD_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - TFD_SELF], rdi
    mov [rbp - TFD_RAW], rsi
    mov [rbp - TFD_LEN], rdx
    mov [rbp - TFD_FINAL], rcx
    mov qword [rbp - TFD_COMB], 0

    ; Combine carry bytes (0..3) with incoming bytes if carry > 0
    movzx r12d, byte [rbx + PyTextIOWrapperObject.t_utf8_clen]
    test r12d, r12d
    jz .tfd_no_carry
    lea rdi, [rdx + r12]
    call ap_malloc
    mov [rbp - TFD_COMB], rax
    xor ecx, ecx
.tfd_copy_carry:
    cmp ecx, r12d
    jge .tfd_carry_copied
    mov r8b, [rbx + PyTextIOWrapperObject.t_utf8_carry + rcx]
    mov [rax + rcx], r8b
    inc ecx
    jmp .tfd_copy_carry
.tfd_carry_copied:
    mov rdx, [rbp - TFD_LEN]
    test rdx, rdx
    jz .tfd_carry_done
    lea rdi, [rax + r12]
    mov rsi, [rbp - TFD_RAW]
    call ap_memcpy
.tfd_carry_done:
    mov byte [rbx + PyTextIOWrapperObject.t_utf8_clen], 0
    mov rax, [rbp - TFD_COMB]
    mov [rbp - TFD_RAW], rax
    add [rbp - TFD_LEN], r12

.tfd_no_carry:
    mov eax, [rbx + PyTextIOWrapperObject.t_fast_enc]
    cmp eax, TW_ENC_UTF8
    je .tfd_utf8
    cmp eax, TW_ENC_ASCII
    je .tfd_ascii
    ; else TW_ENC_LATIN1

.tfd_latin1:
    ; Convert Latin-1 bytes to UTF-8 PyStrObject via bytes_latin1_to_str
    mov rdi, [rbp - TFD_RAW]
    mov rsi, [rbp - TFD_LEN]
    test rsi, rsi
    jz .tfd_apply_empty
    call bytes_latin1_to_str
    mov r12, rax
    mov rdi, [rbp - TFD_COMB]
    test rdi, rdi
    jz .tfd_l1_nl
    mov qword [rbp - TFD_COMB], 0
    call ap_free
.tfd_l1_nl:
    ; Apply universal newlines if nl_mode in (TW_NL_NONE, TW_NL_EMPTY)
    mov eax, [rbx + PyTextIOWrapperObject.t_nl_mode]
    cmp eax, TW_NL_EMPTY
    ja .tfd_ret_r12
    movzx ecx, byte [rbx + PyTextIOWrapperObject.t_pending_cr]
    mov [rbp - TFD_PCR], ecx
    mov ecx, [rbx + PyTextIOWrapperObject.t_seennl]
    mov [rbp - TFD_SEEN], ecx
    xor ecx, ecx
    cmp eax, TW_NL_NONE
    sete cl
    sub rsp, 16
    mov rax, [rbp - TFD_FINAL]
    mov [rsp], rax
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, [r12 + PyStrObject.ob_size]
    mov rdx, [r12 + PyStrObject.ob_length]
    lea r8, [rbp - TFD_PCR]
    lea r9, [rbp - TFD_SEEN]
    call nld_apply_newlines
    add rsp, 16
    mov r13, rax
    mov rdi, r12
    call obj_decref
    mov eax, [rbp - TFD_PCR]
    mov [rbx + PyTextIOWrapperObject.t_pending_cr], al
    mov eax, [rbp - TFD_SEEN]
    mov [rbx + PyTextIOWrapperObject.t_seennl], eax
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    leave
    ret
.tfd_ret_r12:
    mov rax, r12
    pop r13
    pop r12
    pop rbx
    leave
    ret

.tfd_ascii:
    ; Validate all bytes < 0x80 using SSE2 pmovmskb
    mov rdi, [rbp - TFD_RAW]
    mov rsi, [rbp - TFD_LEN]
    xor ecx, ecx
.tfd_asc_vec:
    lea r8, [rcx + 16]
    cmp r8, rsi
    ja .tfd_asc_scal
    movdqu xmm0, [rdi + rcx]
    pmovmskb eax, xmm0
    test eax, eax
    jnz .tfd_asc_err
    mov rcx, r8
    jmp .tfd_asc_vec
.tfd_asc_scal:
    cmp rcx, rsi
    jge .tfd_valid_ascii
    test byte [rdi + rcx], 0x80
    jnz .tfd_asc_err
    inc rcx
    jmp .tfd_asc_scal
.tfd_asc_err:
    ; Raise exact UnicodeDecodeError via _bytes_decode_impl([bytes, enc], 2)
    mov rdi, [rbp - TFD_RAW]
    mov rsi, [rbp - TFD_LEN]
    call bytes_from_data
    mov r12, rax
    lea rdi, [rel nld_str_ascii]
    call str_from_cstr_heap
    mov r13, rax
    sub rsp, 16
    mov [rsp], r12
    mov [rsp + 8], r13
    mov rdi, rsp
    mov esi, 2
    call _bytes_decode_impl     ; err: raises UnicodeDecodeError
    add rsp, 16
    mov rdi, r13
    call obj_decref
    mov rdi, r12
    call obj_decref
    jmp .tfd_fail

.tfd_utf8:
    mov rdi, [rbp - TFD_RAW]
    mov rsi, [rbp - TFD_LEN]
    test rsi, rsi
    jz .tfd_apply_empty
    call bytes_utf8_check       ; rax = -1 valid, else err idx (edx = 2 -> truncated)
    cmp rax, -1
    je .tfd_utf8_valid
    ; Truncated trailing sequence on non-final read -> hold back in t_utf8_carry!
    cmp edx, 2
    jne .tfd_utf8_err
    cmp qword [rbp - TFD_FINAL], 0
    jne .tfd_utf8_err
    ; Hold back [rax .. TFD_LEN) in t_utf8_carry (1..3 bytes)
    mov rcx, [rbp - TFD_LEN]
    sub rcx, rax
    mov [rbx + PyTextIOWrapperObject.t_utf8_clen], cl
    mov rdi, [rbp - TFD_RAW]
    add rdi, rax
    xor edx, edx
.tfd_save_carry:
    cmp rdx, rcx
    jge .tfd_carry_saved
    mov r8b, [rdi + rdx]
    mov [rbx + PyTextIOWrapperObject.t_utf8_carry + rdx], r8b
    inc rdx
    jmp .tfd_save_carry
.tfd_carry_saved:
    mov [rbp - TFD_LEN], rax
    test rax, rax
    jz .tfd_apply_empty
    jmp .tfd_utf8_valid

.tfd_utf8_err:
    mov rdi, [rbp - TFD_RAW]
    mov rsi, [rbp - TFD_LEN]
    call bytes_from_data
    mov r12, rax
    lea rdi, [rel nld_str_utf8]
    call str_from_cstr_heap
    mov r13, rax
    sub rsp, 16
    mov [rsp], r12
    mov [rsp + 8], r13
    mov rdi, rsp
    mov esi, 2
    call _bytes_decode_impl     ; err: raises UnicodeDecodeError
    add rsp, 16
    mov rdi, r13
    call obj_decref
    mov rdi, r12
    call obj_decref
    jmp .tfd_fail

.tfd_utf8_valid:
    ; Check quickly if all bytes are ASCII (SSE2 pmovmskb) so we avoid counting cp
    mov rdi, [rbp - TFD_RAW]
    mov rsi, [rbp - TFD_LEN]
    xor ecx, ecx
.tfd_chk_asc_vec:
    lea r8, [rcx + 16]
    cmp r8, rsi
    ja .tfd_chk_asc_scal
    movdqu xmm0, [rdi + rcx]
    pmovmskb eax, xmm0
    test eax, eax
    jnz .tfd_count_nonascii
    mov rcx, r8
    jmp .tfd_chk_asc_vec
.tfd_chk_asc_scal:
    cmp rcx, rsi
    jge .tfd_valid_ascii
    test byte [rdi + rcx], 0x80
    jnz .tfd_count_nonascii
    inc rcx
    jmp .tfd_chk_asc_scal

.tfd_count_nonascii:
    mov rdi, [rbp - TFD_RAW]
    mov rsi, [rbp - TFD_LEN]
    call tw_utf8_count_cp
    mov rdx, rax                ; rdx = nchars
    jmp .tfd_emit_utf8

.tfd_valid_ascii:
    mov rdx, [rbp - TFD_LEN]    ; nchars == nbytes

.tfd_emit_utf8:
    mov eax, [rbx + PyTextIOWrapperObject.t_nl_mode]
    cmp eax, TW_NL_EMPTY
    jbe .tfd_with_nl
    ; Non-universal newline mode: allocate str directly!
    mov rdi, [rbp - TFD_LEN]
    mov rsi, rdx
    call str_alloc_bytes
    mov r12, rax
    mov rdx, [rbp - TFD_LEN]
    test rdx, rdx
    jz .tfd_free_ret
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, [rbp - TFD_RAW]
    call ap_memcpy
    jmp .tfd_free_ret

.tfd_apply_empty:
    xor edx, edx
    mov eax, [rbx + PyTextIOWrapperObject.t_nl_mode]
    cmp eax, TW_NL_EMPTY
    jbe .tfd_with_nl
    xor edi, edi
    xor esi, esi
    call str_alloc_bytes
    mov r12, rax
    jmp .tfd_free_ret

.tfd_with_nl:
    movzx ecx, byte [rbx + PyTextIOWrapperObject.t_pending_cr]
    mov [rbp - TFD_PCR], ecx
    mov ecx, [rbx + PyTextIOWrapperObject.t_seennl]
    mov [rbp - TFD_SEEN], ecx
    xor ecx, ecx
    cmp eax, TW_NL_NONE
    sete cl
    sub rsp, 16
    mov rax, [rbp - TFD_FINAL]
    mov [rsp], rax
    mov rdi, [rbp - TFD_RAW]
    mov rsi, [rbp - TFD_LEN]
    ; rdx = nchars
    lea r8, [rbp - TFD_PCR]
    lea r9, [rbp - TFD_SEEN]
    call nld_apply_newlines
    add rsp, 16
    mov r12, rax
    mov eax, [rbp - TFD_PCR]
    mov [rbx + PyTextIOWrapperObject.t_pending_cr], al
    mov eax, [rbp - TFD_SEEN]
    mov [rbx + PyTextIOWrapperObject.t_seennl], eax

.tfd_free_ret:
    mov rdi, [rbp - TFD_COMB]
    test rdi, rdi
    jz .tfd_done
    call ap_free
.tfd_done:
    mov rax, r12
    pop r13
    pop r12
    pop rbx
    leave
    ret
.tfd_fail:
    mov rdi, [rbp - TFD_COMB]
    test rdi, rdi
    jz .tfd_fail_ret
    call ap_free
.tfd_fail_ret:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tw_fast_decode_bytes

;; ============================================================================
;; IncrementalNewlineDecoder methods
;; ============================================================================
;; nld_new_fn(rdi = args, rsi = nargs) -> rax = PyNLDecoderObject* or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL nld_new_fn, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov qword [gs:ThreadState.kw_names_pending], 0
    test rsi, rsi
    jz .nldn_argerr
    mov rbx, [rdi + ARG0]
    V_TEST_PTR rbx, rax
    ja .nldn_badtype
    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rel type_type]
    call type_is_subtype
    test eax, eax
    jz .nldn_badtype
    mov rdi, rbx
    mov rsi, [rel io_nldecoder_type]
    call type_is_subtype
    test eax, eax
    jz .nldn_badtype
    mov rdi, rbx
    call instance_new
    ERR_NULL .nldn_fail
    pop rbx
    leave
    ret
.nldn_badtype:
    SET_EXC exc_TypeError_type, "IncrementalNewlineDecoder.__new__(X): X is not a subtype"
    jmp .nldn_fail
.nldn_argerr:
    SET_EXC exc_TypeError_type, "IncrementalNewlineDecoder.__new__(): not enough arguments"
.nldn_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC nld_new_fn

;; ============================================================================
;; nld_init_fn(self, decoder, translate, errors='strict') -> None or 0
;; Fails: 0
;; ============================================================================
NLDI_SELF   equ 8
NLDI_DEC    equ 16
NLDI_TRANS  equ 24
NLDI_ERR    equ 32
NLDI_KW_ERR equ 48
NLDI_KW_TR  equ 56
NLDI_KW_DEC equ 64
NLDI_FRAME  equ 64              ; + 2 pushes = 80, 16-aligned
DEF_FUNC_LOCAL nld_init_fn, NLDI_FRAME
    push rbx
    push r12
    test rsi, rsi
    jz .nldi_argerr
    mov rbx, [rdi + ARG0]
    mov [rbp - NLDI_SELF], rbx
    mov qword [rbp - NLDI_DEC], 0
    mov qword [rbp - NLDI_TRANS], 0
    mov qword [rbp - NLDI_ERR], 0

    cmp qword [gs:ThreadState.kw_names_pending], 0
    jne .nldi_kw

    cmp rsi, 3
    jl .nldi_missing
    cmp rsi, 4
    jg .nldi_toomany
    mov rax, [rdi + ARG1]
    mov [rbp - NLDI_DEC], rax
    mov rax, [rdi + ARG2]
    mov [rbp - NLDI_TRANS], rax
    cmp rsi, 4
    jne .nldi_apply
    mov rax, [rdi + ARG3]
    mov [rbp - NLDI_ERR], rax
    jmp .nldi_apply

.nldi_kw:
    mov qword [rbp - NLDI_KW_DEC], 0
    mov qword [rbp - NLDI_KW_TR], 0
    mov qword [rbp - NLDI_KW_ERR], 0
    lea r12, [rdi + ARG1]
    mov rdi, r12
    dec rsi
    lea rdx, [rel nld_init_kwnames]
    lea rcx, [rbp - NLDI_KW_DEC]
    lea r8, [rel nld_kw_init_fn]
    call math_bind_kw_named
    ERR_M1 .nldi_fail
    cmp rax, 3
    jg .nldi_toomany
    mov rcx, [rbp - NLDI_KW_DEC]
    mov [rbp - NLDI_DEC], rcx
    mov rcx, [rbp - NLDI_KW_TR]
    mov [rbp - NLDI_TRANS], rcx
    mov rcx, [rbp - NLDI_KW_ERR]
    mov [rbp - NLDI_ERR], rcx
    test rax, rax
    jz .nldi_chk_req
    cmp qword [rbp - NLDI_DEC], 0
    jne .nldi_dup
    mov rcx, [r12 + ARG0]
    mov [rbp - NLDI_DEC], rcx
    cmp rax, 1
    je .nldi_chk_req
    cmp qword [rbp - NLDI_TRANS], 0
    jne .nldi_dup
    mov rcx, [r12 + ARG1]
    mov [rbp - NLDI_TRANS], rcx
    cmp rax, 2
    je .nldi_chk_req
    cmp qword [rbp - NLDI_ERR], 0
    jne .nldi_dup
    mov rcx, [r12 + ARG2]
    mov [rbp - NLDI_ERR], rcx
.nldi_chk_req:
    cmp qword [rbp - NLDI_DEC], 0
    je .nldi_missing
    cmp qword [rbp - NLDI_TRANS], 0
    je .nldi_missing

.nldi_apply:
    mov rdi, [rbp - NLDI_TRANS]
    call obj_is_true
    ERR_M1 .nldi_fail
    mov [rbx + PyNLDecoderObject.nld_translate], eax
    mov dword [rbx + PyNLDecoderObject.nld_seennl], 0
    mov dword [rbx + PyNLDecoderObject.nld_pendingcr], 0
    mov dword [rbx + PyNLDecoderObject.nld_inited], 1

    ; Store decoder (None -> 0)
    mov rax, [rbp - NLDI_DEC]
    IS_NONE rax
    jne .nldi_keep_dec
    xor eax, eax
    jmp .nldi_swap_dec
.nldi_keep_dec:
    INCREF_V rax, rcx
.nldi_swap_dec:
    mov rdi, [rbx + PyNLDecoderObject.nld_decoder]
    mov [rbx + PyNLDecoderObject.nld_decoder], rax
    test rdi, rdi
    jz .nldi_set_err
    DECREF_V rdi, rcx

.nldi_set_err:
    mov rax, [rbp - NLDI_ERR]
    test rax, rax
    jnz .nldi_have_err
    lea rdi, [rel nld_str_strict]
    call str_from_cstr_heap
    jmp .nldi_swap_err
.nldi_have_err:
    INCREF_V rax, rcx
.nldi_swap_err:
    mov rdi, [rbx + PyNLDecoderObject.nld_errors]
    mov [rbx + PyNLDecoderObject.nld_errors], rax
    test rdi, rdi
    jz .nldi_ok
    DECREF_V rdi, rcx
.nldi_ok:
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.nldi_dup:
    SET_EXC exc_TypeError_type, "IncrementalNewlineDecoder() got multiple values for argument"
    jmp .nldi_fail
.nldi_missing:
    SET_EXC exc_TypeError_type, "IncrementalNewlineDecoder() missing required argument"
    jmp .nldi_fail
.nldi_toomany:
    SET_EXC exc_TypeError_type, "IncrementalNewlineDecoder() takes at most 3 arguments"
    jmp .nldi_fail
.nldi_argerr:
    SET_EXC exc_TypeError_type, "IncrementalNewlineDecoder.__init__() missing self"
.nldi_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC nld_init_fn

;; ============================================================================
;; nld_decode_fn(self, input, final=False) -> str or 0
;; Fails: 0
;; ============================================================================
NLDD_SELF  equ 8
NLDD_IN    equ 16
NLDD_FINAL equ 24
NLDD_STR   equ 32
NLDD_OWN   equ 40
NLDD_KW_F  equ 48
NLDD_KW_IN equ 56
NLDD_FRAME equ 64               ; + 2 pushes = 80, 16-aligned
DEF_FUNC_LOCAL nld_decode_fn, NLDD_FRAME
    push rbx
    push r12
    test rsi, rsi
    jz .nldd_argerr
    mov rbx, [rdi + ARG0]
    mov [rbp - NLDD_SELF], rbx
    mov qword [rbp - NLDD_IN], 0
    mov qword [rbp - NLDD_FINAL], 0
    mov qword [rbp - NLDD_OWN], 0

    cmp qword [gs:ThreadState.kw_names_pending], 0
    jne .nldd_kw
    cmp rsi, 2
    jl .nldd_missing
    cmp rsi, 3
    jg .nldd_toomany
    mov rax, [rdi + ARG1]
    mov [rbp - NLDD_IN], rax
    cmp rsi, 3
    jne .nldd_have_args
    mov rax, [rdi + ARG2]
    mov [rbp - NLDD_FINAL], rax
    jmp .nldd_have_args

.nldd_kw:
    mov qword [rbp - NLDD_KW_IN], 0
    mov qword [rbp - NLDD_KW_F], 0
    lea r12, [rdi + ARG1]
    mov rdi, r12
    dec rsi
    lea rdx, [rel nld_dec_kwnames]
    lea rcx, [rbp - NLDD_KW_IN]
    lea r8, [rel nld_kw_dec_fn]
    call math_bind_kw_named
    ERR_M1 .nldd_fail
    cmp rax, 2
    jg .nldd_toomany
    mov rcx, [rbp - NLDD_KW_IN]
    mov [rbp - NLDD_IN], rcx
    mov rcx, [rbp - NLDD_KW_F]
    mov [rbp - NLDD_FINAL], rcx
    test rax, rax
    jz .nldd_chk_in
    cmp qword [rbp - NLDD_IN], 0
    jne .nldd_dup
    mov rcx, [r12 + ARG0]
    mov [rbp - NLDD_IN], rcx
    cmp rax, 1
    je .nldd_chk_in
    cmp qword [rbp - NLDD_FINAL], 0
    jne .nldd_dup
    mov rcx, [r12 + ARG1]
    mov [rbp - NLDD_FINAL], rcx
.nldd_chk_in:
    cmp qword [rbp - NLDD_IN], 0
    je .nldd_missing

.nldd_have_args:
    ; Convert final to 0/1
    mov rdi, [rbp - NLDD_FINAL]
    test rdi, rdi
    jz .nldd_final_zero
    call obj_is_true
    ERR_M1 .nldd_fail
    mov [rbp - NLDD_FINAL], rax
    jmp .nldd_decode_inner
.nldd_final_zero:
    mov qword [rbp - NLDD_FINAL], 0

.nldd_decode_inner:
    cmp dword [rbx + PyNLDecoderObject.nld_inited], 0
    je .nldd_uninit
    mov rdi, [rbx + PyNLDecoderObject.nld_decoder]
    test rdi, rdi
    jz .nldd_no_inner
    ; Call self.decoder.decode(input, final)
    lea rsi, [rel nld_n_decode]
    mov rdx, [rbp - NLDD_IN]
    lea rcx, [rel bool_false]
    cmp qword [rbp - NLDD_FINAL], 0
    je .nldd_call_inner
    lea rcx, [rel bool_true]
.nldd_call_inner:
    call buf_call_method_2
    ERR_NULL .nldd_fail
    mov [rbp - NLDD_STR], rax
    mov qword [rbp - NLDD_OWN], 1
    jmp .nldd_check_str

.nldd_no_inner:
    mov rax, [rbp - NLDD_IN]
    mov [rbp - NLDD_STR], rax

.nldd_check_str:
    mov r12, [rbp - NLDD_STR]
    V_TEST_PTR r12, rax
    ja .nldd_bad_str
    mov rax, [r12 + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .nldd_run_nl
    mov rdi, rax
    lea rsi, [rel str_type]
    call type_is_subtype
    test eax, eax
    jz .nldd_bad_str

.nldd_run_nl:
    sub rsp, 16
    mov rax, [rbp - NLDD_FINAL]
    mov [rsp], rax
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, [r12 + PyStrObject.ob_size]
    mov rdx, [r12 + PyStrObject.ob_length]
    mov ecx, [rbx + PyNLDecoderObject.nld_translate]
    lea r8, [rbx + PyNLDecoderObject.nld_pendingcr]
    lea r9, [rbx + PyNLDecoderObject.nld_seennl]
    call nld_apply_newlines
    add rsp, 16
    mov rbx, rax
    cmp qword [rbp - NLDD_OWN], 0
    je .nldd_ret
    mov rdi, [rbp - NLDD_STR]
    call obj_decref
.nldd_ret:
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.nldd_bad_str:
    cmp qword [rbp - NLDD_OWN], 0
    je .nldd_bad_str_set
    mov rdi, r12
    DECREF_V rdi, rcx
.nldd_bad_str_set:
    SET_EXC exc_TypeError_type, "decoder should return a string result"
    jmp .nldd_fail
.nldd_dup:
    SET_EXC exc_TypeError_type, "decode() got multiple values for argument"
    jmp .nldd_fail
.nldd_missing:
    SET_EXC exc_TypeError_type, "decode() missing required argument 'input'"
    jmp .nldd_fail
.nldd_toomany:
    SET_EXC exc_TypeError_type, "decode() takes at most 2 arguments"
    jmp .nldd_fail
.nldd_argerr:
    SET_EXC exc_TypeError_type, "decode() missing self"
    jmp .nldd_fail
.nldd_uninit:
    SET_EXC exc_ValueError_type, "IncrementalNewlineDecoder.__init__() not called"
.nldd_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC nld_decode_fn

;; ============================================================================
;; nld_getstate_fn(self) -> (bytes, flag) or 0
;; Fails: 0
;; ============================================================================
NLDG_BUF   equ 8
NLDG_FLAG  equ 16
NLDG_FRAME equ 16               ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL nld_getstate_fn, NLDG_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "getstate() takes no keyword arguments", .nldg_fail
    cmp rsi, 1
    jne .nldg_arity
    mov rbx, [rdi + ARG0]
    cmp dword [rbx + PyNLDecoderObject.nld_inited], 0
    je .nldg_uninit
    mov rdi, [rbx + PyNLDecoderObject.nld_decoder]
    test rdi, rdi
    jz .nldg_no_inner

    lea rsi, [rel nld_n_getstate]
    call buf_call_method_0
    ERR_NULL .nldg_fail
    mov r12, rax
    V_TEST_PTR r12, rax
    ja .nldg_bad_state
    mov rdi, [r12 + PyObject.ob_type]
    IS_TYPE rdi, tuple_type
    je .nldg_tup_ok
    lea rsi, [rel tuple_type]
    call type_is_subtype
    test eax, eax
    jz .nldg_bad_state
.nldg_tup_ok:
    cmp qword [r12 + PyTupleObject.ob_size], 2
    jne .nldg_bad_state
    mov rdx, [r12 + PyTupleObject.ob_item]
    mov rax, [rdx]
    INCREF_V rax, rcx
    mov [rbp - NLDG_BUF], rax
    mov rdi, [rdx + 8]
    call obj_as_index
    ERR_M1 .nldg_drop_inner
    shl rax, 1
    mov ecx, [rbx + PyNLDecoderObject.nld_pendingcr]
    or rax, rcx
    mov [rbp - NLDG_FLAG], rax
    mov rdi, r12
    call obj_decref
    jmp .nldg_build

.nldg_no_inner:
    xor edi, edi
    call bytes_new
    mov [rbp - NLDG_BUF], rax
    mov eax, [rbx + PyNLDecoderObject.nld_pendingcr]
    mov [rbp - NLDG_FLAG], rax

.nldg_build:
    mov edi, 2
    call tuple_new
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - NLDG_BUF]
    mov [rdx], rcx
    mov rcx, [rbp - NLDG_FLAG]
    V_PACK_I64 rcx, r8
    mov [rdx + 8], rcx
    pop r12
    pop rbx
    leave
    ret
.nldg_drop_inner:
    mov rdi, [rbp - NLDG_BUF]
    DECREF_V rdi, rcx
    mov rdi, r12
    call obj_decref
    jmp .nldg_fail
.nldg_bad_state:
    mov rdi, r12
    DECREF_V rdi, rcx
    SET_EXC exc_TypeError_type, "illegal state argument"
    jmp .nldg_fail
.nldg_arity:
    SET_EXC exc_TypeError_type, "getstate() takes no arguments"
    jmp .nldg_fail
.nldg_uninit:
    SET_EXC exc_ValueError_type, "IncrementalNewlineDecoder.__init__() not called"
.nldg_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC nld_getstate_fn

;; ============================================================================
;; nld_setstate_fn(self, state) -> None or 0
;; Fails: 0
;; ============================================================================
NLDS_SELF  equ 8
NLDS_TUP   equ 16
NLDS_FRAME equ 16               ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL nld_setstate_fn, NLDS_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "setstate() takes no keyword arguments", .nlds_fail
    cmp rsi, 2
    jne .nlds_arity
    mov rbx, [rdi + ARG0]
    cmp dword [rbx + PyNLDecoderObject.nld_inited], 0
    je .nlds_uninit
    mov [rbp - NLDS_SELF], rbx
    mov r12, [rdi + ARG1]
    V_TEST_PTR r12, rax
    ja .nlds_bad_state
    mov rdi, [r12 + PyObject.ob_type]
    IS_TYPE rdi, tuple_type
    je .nlds_tup_ok
    lea rsi, [rel tuple_type]
    call type_is_subtype
    test eax, eax
    jz .nlds_bad_state
.nlds_tup_ok:
    cmp qword [r12 + PyTupleObject.ob_size], 2
    jne .nlds_bad_state
    mov rdx, [r12 + PyTupleObject.ob_item]
    mov rdi, [rdx + 8]
    call obj_as_index
    ERR_M1 .nlds_fail
    mov rcx, rax
    and ecx, 1
    mov [rbx + PyNLDecoderObject.nld_pendingcr], ecx
    mov rdi, [rbx + PyNLDecoderObject.nld_decoder]
    test rdi, rdi
    jz .nlds_ok
    ; Call self.decoder.setstate((buf, flag >> 1))
    sar rax, 1
    push rax
    sub rsp, 8
    mov edi, 2
    call tuple_new
    mov [rbp - NLDS_TUP], rax
    add rsp, 8
    pop rcx
    mov rdx, [r12 + PyTupleObject.ob_item]
    mov r8, [rdx]
    INCREF_V r8, r9
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx], r8
    V_PACK_I64 rcx, r9
    mov [rdx + 8], rcx
    mov rdi, [rbx + PyNLDecoderObject.nld_decoder]
    lea rsi, [rel nld_n_setstate]
    mov rdx, rax
    call buf_call_method_1      ; err: checked after releasing tuple
    mov r12, rax
    mov rdi, [rbp - NLDS_TUP]
    call obj_decref
    test r12, r12
    jz .nlds_fail
    DECREF_V r12, rcx
.nlds_ok:
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.nlds_bad_state:
    SET_EXC exc_TypeError_type, "illegal state argument"
    jmp .nlds_fail
.nlds_arity:
    SET_EXC exc_TypeError_type, "setstate() takes exactly one argument"
    jmp .nlds_fail
.nlds_uninit:
    SET_EXC exc_ValueError_type, "IncrementalNewlineDecoder.__init__() not called"
.nlds_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC nld_setstate_fn

;; ============================================================================
;; nld_reset_fn(self) -> None or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL nld_reset_fn, 8  ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "reset() takes no keyword arguments", .nldr_fail
    cmp rsi, 1
    jne .nldr_arity
    mov rbx, [rdi + ARG0]
    cmp dword [rbx + PyNLDecoderObject.nld_inited], 0
    je .nldr_uninit
    mov dword [rbx + PyNLDecoderObject.nld_seennl], 0
    mov dword [rbx + PyNLDecoderObject.nld_pendingcr], 0
    mov rdi, [rbx + PyNLDecoderObject.nld_decoder]
    test rdi, rdi
    jz .nldr_ok
    lea rsi, [rel nld_n_reset]
    call buf_call_method_0
    ERR_NULL .nldr_fail
    DECREF_V rax, rcx
.nldr_ok:
    RET_NONE
    pop rbx
    leave
    ret
.nldr_arity:
    SET_EXC exc_TypeError_type, "reset() takes no arguments"
    jmp .nldr_fail
.nldr_uninit:
    SET_EXC exc_ValueError_type, "IncrementalNewlineDecoder.__init__() not called"
.nldr_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC nld_reset_fn

;; ============================================================================
;; nld_newlines_get_fn(self) -> None / str / tuple or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL nld_newlines_get_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi + ARG0]
    cmp dword [rbx + PyNLDecoderObject.nld_inited], 0
    je .nldn_uninit
    mov edi, [rbx + PyNLDecoderObject.nld_seennl]
    call tw_newlines_from_mask
    pop rbx
    leave
    ret
.nldn_uninit:
    SET_EXC exc_ValueError_type, "IncrementalNewlineDecoder.__init__() not called"
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC nld_newlines_get_fn

;; ============================================================================
;; nld_errors_get_fn(self) -> str or None
;; ============================================================================
DEF_FUNC_LOCAL nld_errors_get_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi + ARG0]
    mov rax, [rbx + PyNLDecoderObject.nld_errors]
    test rax, rax
    jz .nlde_none
    INCREF_V rax, rcx
    pop rbx
    leave
    ret
.nlde_none:
    RET_NONE
    pop rbx
    leave
    ret
END_FUNC nld_errors_get_fn

;; ============================================================================
;; nld_traverse(rdi = self, r14 = visitproc) -> rax = 0
;; ============================================================================
DEF_FUNC_LOCAL nld_traverse, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyNLDecoderObject.inst_dict]
    call gc_visit_inst_dict
    mov rdi, [rbx + PyNLDecoderObject.nld_decoder]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyNLDecoderObject.nld_errors]
    VISIT_V rdi, rax
    mov rax, [rbx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .nldt_done
    VISIT_PTR rax
.nldt_done:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC nld_traverse

;; ============================================================================
;; nld_clear(rdi = self) -> rax = 0
;; ============================================================================
DEF_FUNC_LOCAL nld_clear, 8     ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyNLDecoderObject.inst_dict]
    test rdi, rdi
    jz .nldc_dec
    mov qword [rbx + PyNLDecoderObject.inst_dict], 0
    call obj_decref
.nldc_dec:
    mov rdi, [rbx + PyNLDecoderObject.nld_decoder]
    test rdi, rdi
    jz .nldc_err
    mov qword [rbx + PyNLDecoderObject.nld_decoder], 0
    DECREF_V rdi, rcx
.nldc_err:
    mov rdi, [rbx + PyNLDecoderObject.nld_errors]
    test rdi, rdi
    jz .nldc_done
    mov qword [rbx + PyNLDecoderObject.nld_errors], 0
    DECREF_V rdi, rcx
.nldc_done:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC nld_clear

;; ============================================================================
;; nld_dealloc(rdi = self) -> void
;; ============================================================================
DEF_FUNC_LOCAL nld_dealloc, 8   ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyNLDecoderObject.nld_decoder]
    test rdi, rdi
    jz .nldd_err
    mov qword [rbx + PyNLDecoderObject.nld_decoder], 0
    DECREF_V rdi, rcx
.nldd_err:
    mov rdi, [rbx + PyNLDecoderObject.nld_errors]
    test rdi, rdi
    jz .nldd_zero
    mov qword [rbx + PyNLDecoderObject.nld_errors], 0
    DECREF_V rdi, rcx
.nldd_zero:
    mov dword [rbx + PyNLDecoderObject.nld_translate], 0
    mov dword [rbx + PyNLDecoderObject.nld_seennl], 0
    mov dword [rbx + PyNLDecoderObject.nld_pendingcr], 0
    mov dword [rbx + PyNLDecoderObject.nld_inited], 0
    mov rdi, rbx
    pop rbx
    leave
    jmp [rel nld_base_dealloc]
END_FUNC nld_dealloc

;; ============================================================================
;; io_make_nldecoder() -> rax = IncrementalNewlineDecoder PyTypeObject*
;; ============================================================================
MNLD_NS    equ 8
MNLD_NAME  equ 16
MNLD_MOD   equ 24
MNLD_ATTR  equ 32
MNLD_FRAME equ 40               ; + 1 push = 48, 16-aligned
DEF_FUNC io_make_nldecoder, MNLD_FRAME
    push rbx
    call dict_new
    mov rbx, rax
    mov [rbp - MNLD_NS], rax

    mov rdi, rbx
    lea rsi, [rel nld_new_fn]
    call dict_add_new
    IO_METHOD_KW im_n_init,     nld_init_fn
    IO_METHOD_KW nld_n_decode,  nld_decode_fn
    IO_METHOD nld_n_getstate,   nld_getstate_fn
    IO_METHOD nld_n_setstate,   nld_setstate_fn
    IO_METHOD nld_n_reset,      nld_reset_fn
    IO_PROPERTY nld_a_newlines, nld_newlines_get_fn
    IO_PROPERTY nld_a_errors,   nld_errors_get_fn

    lea rdi, [rel im_n_module]
    call str_from_cstr_heap
    mov [rbp - MNLD_MOD], rax
    lea rdi, [rel im_modattr]
    call str_from_cstr_heap
    mov [rbp - MNLD_ATTR], rax
    mov rdi, rbx
    mov rsi, [rbp - MNLD_MOD]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - MNLD_ATTR]
    call obj_decref
    mov rdi, [rbp - MNLD_MOD]
    call obj_decref

    lea rdi, [rel nld_a_doc]
    call str_from_cstr_heap
    mov [rbp - MNLD_MOD], rax
    lea rdi, [rel nld_doc_str]
    call str_from_cstr_heap
    mov [rbp - MNLD_ATTR], rax
    mov rdi, rbx
    mov rsi, [rbp - MNLD_MOD]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - MNLD_ATTR]
    call obj_decref
    mov rdi, [rbp - MNLD_MOD]
    call obj_decref

    lea rdi, [rel im_n_NLDecoder]
    call str_from_cstr_heap
    mov [rbp - MNLD_NAME], rax
    mov rdi, rax
    xor esi, esi
    mov rdx, [rbp - MNLD_NS]
    call type_from_parts
    mov rbx, rax
    mov rdi, rbx
    call type_stamp_methods
    mov rdi, [rbp - MNLD_NAME]
    call obj_decref

    mov qword [rbx + PyTypeObject.tp_basicsize], PyNLDecoderObject_size
    mov rdi, rbx
    extern type_mark_opaque
    call type_mark_opaque
    mov [rel io_nldecoder_type], rbx
    mov rax, [rbx + PyTypeObject.tp_dealloc]
    mov [rel nld_base_dealloc], rax
    lea rax, [rel nld_dealloc]
    mov [rbx + PyTypeObject.tp_dealloc], rax
    lea rax, [rel nld_traverse]
    mov [rbx + PyTypeObject.tp_traverse], rax
    lea rax, [rel nld_clear]
    mov [rbx + PyTypeObject.tp_clear], rax

    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC io_make_nldecoder
