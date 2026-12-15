; io_text_types.asm - _io.TextIOWrapper Python methods, properties, and cookies
;
; Builds the native _io.TextIOWrapper heaptype (and registers both
; IncrementalNewlineDecoder and TextIOWrapper into _iocore), implementing
; __init__, reconfigure, read/readline/write/iter/next, tell/seek cookies,
; flush/close/detach/truncate, properties, and GC/dealloc hooks.

%include "macros.inc"
%include "object.inc"
%include "io.inc"

; --- from io.asm / io_buffered.asm / io_text_codec.asm / io_text.asm ---
extern dict_set
extern dict_set_str
extern io_bases1
extern io_add_method
extern io_add_property
extern io_unsupported_type
extern io_make_nldecoder
extern buf_flush_native
extern buf_call_method_0
extern buf_call_method_1
extern buf_call_method_2
extern tw_newlines_from_mask
extern tw_classify_encoding
extern tw_check_init
extern tw_check_detached
extern tw_check_buf_fast
extern tw_is_fast_buf
extern tw_buffer_is_closed
extern tw_reset_decoded
extern tw_reset_snapshot
extern tw_writeflush
extern tw_get_encoder
extern tw_materialize_decoder
extern tw_readline_core
extern tw_read_core
extern textiowrapper_write_utf8
extern tw_call_io_helper_2
extern tw_is_str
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

; --- runtime / objects ---
extern ap_free
extern ap_strcmp
extern add_new_staticmethod
extern builtin_func_new
extern property_type
extern property_construct
extern dict_new
extern instance_new
extern int_from_limbs
extern int_type
extern obj_decref
extern obj_is_true
extern obj_as_index
extern obj_as_index_msg
extern obj_repr
extern obj_getattr_raw
extern obj_getattr_opt
extern dunder_call_1
extern str_from_cstr_heap
extern str_concat
extern str_type
extern bytes_from_data
extern bytes_new
extern tuple_new
extern bool_true
extern bool_false
extern ellipsis_singleton
extern exc_ValueError_type
extern exc_TypeError_type
extern exc_OSError_type
extern exc_OverflowError_type
extern exc_StopIteration_type
extern set_exception
extern set_no_attribute
extern exc_fetch
extern exc_restore
extern exc_set_context
extern type_from_parts
extern type_is_subtype
extern type_stamp_methods
extern type_type
extern gc_visit_inst_dict
extern math_bind_kw_named
extern dict_add_builtin_func_kw

global io_make_text_types
global io_textiowrapper_type

section .rodata

im_n_TextIOWrapper:     db "TextIOWrapper", 0
im_n_NLDecoder_reg:     db "IncrementalNewlineDecoder", 0
tw_n_readline:          db "readline", 0
tw_n_reconfigure:       db "reconfigure", 0
tw_n_detach:            db "detach", 0
tw_n_fileno:            db "fileno", 0
tw_n_isatty:            db "isatty", 0
tw_n_dealloc_warn:      db "_dealloc_warn", 0
tw_n_repr:              db "__repr__", 0
tw_n_getstate:          db "__getstate__", 0
tw_n_iter:              db "__iter__", 0
tw_n_next:              db "__next__", 0
tw_n_read1_chk:         db "read1", 0
tw_n_decode_m:          db "decode", 0
tw_n_getstate_m:        db "getstate", 0
tw_n_setstate_m:        db "setstate", 0
tw_n_reset_m:           db "reset", 0
tw_a_encoding:          db "encoding", 0
tw_a_errors:            db "errors", 0
tw_a_line_buffering:    db "line_buffering", 0
tw_a_write_through:     db "write_through", 0
tw_a_buffer:            db "buffer", 0
tw_a_newlines:          db "newlines", 0
tw_a_name:              db "name", 0
tw_a_mode:              db "mode", 0
tw_a_chunk_size:        db "_CHUNK_SIZE", 0
tw_a_finalizing:        db "_finalizing", 0
tw_a_doc:               db "__doc__", 0
tw_msg_size_or_none:    db "argument should be integer or None, not '", 1, "'", 0
tw_doc_str:             db "TextIOWrapper(buffer, encoding=None, errors=None, newline=None, line_buffering=False, write_through=False)", 10, "--", 10, 10, "Character and line based layer over a BufferedIOBase object, buffer.", 0
tw_a_mod:               db "__module__", 0
tw_a_qual:              db "__qualname__", 0

tw_fn_resolve_cfg:      db "_resolve_text_config", 0
tw_fn_resolve_reconf:   db "_resolve_reconfigure_config", 0
tw_str_strict:          db "strict", 0

tw_kw_buffer:           db "buffer", 0
tw_kw_encoding:         db "encoding", 0
tw_kw_errors:           db "errors", 0
tw_kw_newline:          db "newline", 0
tw_kw_line_buf:         db "line_buffering", 0
tw_kw_write_thru:       db "write_through", 0
tw_kw_init_fn:          db "TextIOWrapper", 0
tw_kw_reconf_fn:        db "reconfigure", 0
align 8
tw_init_kwnames:
    dq tw_kw_buffer, tw_kw_encoding, tw_kw_errors
    dq tw_kw_newline, tw_kw_line_buf, tw_kw_write_thru, 0
align 8
tw_reconf_kwnames:
    dq tw_kw_encoding, tw_kw_errors, tw_kw_newline
    dq tw_kw_line_buf, tw_kw_write_thru, 0

tw_msg_bad_nl_type:     db "illegal newline type", 0
tw_msg_bad_nl_val:      db "illegal newline value", 0
tw_msg_closed_read_t:   db "read from closed file", 0
tw_msg_closed_op:       db "I/O operation on closed file.", 0
tw_msg_closed_tell:     db "tell on closed file", 0
tw_msg_not_seekable:    db "underlying stream is not seekable", 0
tw_msg_telling_off:     db "telling position disabled by next() call", 0
tw_msg_cant_reconstruct: db "can't reconstruct logical file position", 0
tw_msg_cant_restore:    db "can't restore logical file position", 0
tw_msg_nonzero_cur:     db "can't do nonzero cur-relative seeks", 0
tw_msg_nonzero_end:     db "can't do nonzero end-relative seeks", 0
tw_msg_bad_whence:      db "unsupported whence", 0
tw_msg_neg_seek:        db "negative seek position", 0
tw_msg_reconf_read:     db "It is not possible to set the encoding or newline of stream after the first read", 0
tw_msg_bad_chunk:       db "a strictly positive integer is required", 0
tw_msg_no_pickle:       db "cannot pickle '_io.TextIOWrapper' object", 0
tw_msg_str_expected:    db "write() argument must be str", 0
tw_msg_int_ovf:         db "Python int too large to convert to C int", 0
tw_msg_repr_lt:         db "<", 0
tw_msg_repr_dot:        db ".", 0
tw_msg_repr_name:       db " name=", 0
tw_msg_repr_mode:       db " mode=", 0
tw_msg_repr_enc:        db " encoding=", 0
tw_msg_repr_gt:         db ">", 0

section .data
align 8
io_textiowrapper_type:  dq 0
tw_base_dealloc:        dq 0

section .text

;; ============================================================================
;; tw_parse_size_or_none(rdi = val) -> rax = size (None -> -1), or -2 with exc
;; Fails: -2
;; ============================================================================
DEF_FUNC_LOCAL tw_parse_size_or_none, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    IS_NONE rbx
    je .tps_none
    V_IS_INT rbx, rax
    jae .tps_imm
    mov rdi, rbx
    lea rsi, [rel tw_msg_size_or_none]
    call obj_as_index_msg
    ERR_M1 .tps_err
    pop rbx
    leave
    ret
.tps_imm:
    mov rax, rbx
    V_TO_I64 rax
    pop rbx
    leave
    ret
.tps_none:
    mov rax, -1
    pop rbx
    leave
    ret
.tps_err:
    mov rax, -2
    pop rbx
    leave
    ret
END_FUNC tw_parse_size_or_none

;; ============================================================================
;; tw_parse_newline(rdi = nl_val) -> eax = TW_NL_* (0..4) or -1 on error
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL tw_parse_newline, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    IS_NONE rbx
    je .tpn_none
    mov rdi, rbx
    call tw_is_str
    test eax, eax
    jz .tpn_badtype
    mov rcx, [rbx + PyStrObject.ob_size]
    test rcx, rcx
    jz .tpn_empty
    cmp rcx, 1
    je .tpn_one
    cmp rcx, 2
    je .tpn_two
    jmp .tpn_badval
.tpn_one:
    mov al, [rbx + PyStrObject.data]
    cmp al, 10
    je .tpn_lf
    cmp al, 13
    je .tpn_cr
    jmp .tpn_badval
.tpn_two:
    cmp byte [rbx + PyStrObject.data], 13
    jne .tpn_badval
    cmp byte [rbx + PyStrObject.data + 1], 10
    jne .tpn_badval
    mov eax, TW_NL_CRLF
    pop rbx
    leave
    ret
.tpn_none:
    mov eax, TW_NL_NONE
    pop rbx
    leave
    ret
.tpn_empty:
    mov eax, TW_NL_EMPTY
    pop rbx
    leave
    ret
.tpn_lf:
    mov eax, TW_NL_LF
    pop rbx
    leave
    ret
.tpn_cr:
    mov eax, TW_NL_CR
    pop rbx
    leave
    ret
.tpn_badtype:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel tw_msg_bad_nl_type]
    call set_exception
    mov rax, -1
    pop rbx
    leave
    ret
.tpn_badval:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel tw_msg_bad_nl_val]
    call set_exception
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC tw_parse_newline

;; ============================================================================
;; tw_configure_inner(rdi = self, rsi = enc_str, rdx = err_str, ecx = nl_mode,
;;                    r8d = line_buf, r9d = write_through) -> rax = 0 ok, -1 err
;; Fails: -1
;; Updates encoding/errors/newline/buffering settings, resets cached codecs,
;; classifies fast encoding, and resets stateful encoder if positioned > 0.
;; ============================================================================
TCI_SELF  equ 8
TCI_ENC   equ 16
TCI_ERR   equ 24
TCI_NL    equ 32
TCI_LB    equ 40
TCI_WT    equ 48
TCI_FRAME equ 56                ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL tw_configure_inner, TCI_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - TCI_SELF], rdi
    mov [rbp - TCI_ENC], rsi
    mov [rbp - TCI_ERR], rdx
    mov [rbp - TCI_NL], rcx
    mov [rbp - TCI_LB], r8
    mov [rbp - TCI_WT], r9

    ; Swap t_encoding (INCREF new, DECREF old)
    INCREF rsi
    mov rdi, [rbx + PyTextIOWrapperObject.t_encoding]
    mov [rbx + PyTextIOWrapperObject.t_encoding], rsi
    test rdi, rdi
    jz .tc_swap_err
    call obj_decref
.tc_swap_err:
    mov rdx, [rbp - TCI_ERR]
    INCREF rdx
    mov rdi, [rbx + PyTextIOWrapperObject.t_errors]
    mov [rbx + PyTextIOWrapperObject.t_errors], rdx
    test rdi, rdi
    jz .tc_clr_codecs
    call obj_decref

.tc_clr_codecs:
    mov rdi, [rbx + PyTextIOWrapperObject.t_encoder]
    test rdi, rdi
    jz .tc_clr_dec
    mov qword [rbx + PyTextIOWrapperObject.t_encoder], 0
    DECREF_V rdi, rcx
.tc_clr_dec:
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    test rdi, rdi
    jz .tc_set_flags
    mov qword [rbx + PyTextIOWrapperObject.t_decoder], 0
    DECREF_V rdi, rcx

.tc_set_flags:
    mov eax, [rbp - TCI_NL]
    mov [rbx + PyTextIOWrapperObject.t_nl_mode], eax
    mov dword [rbx + PyTextIOWrapperObject.t_seennl], 0
    mov byte [rbx + PyTextIOWrapperObject.t_utf8_clen], 0
    mov byte [rbx + PyTextIOWrapperObject.t_pending_cr], 0

    and dword [rbx + PyTextIOWrapperObject.t_flags], ~(TW_LINE_BUF | TW_WRITE_THROUGH | TW_STRICT_ERR)
    cmp qword [rbp - TCI_LB], 0
    je .tc_no_lb
    or dword [rbx + PyTextIOWrapperObject.t_flags], TW_LINE_BUF
.tc_no_lb:
    cmp qword [rbp - TCI_WT], 0
    je .tc_no_wt
    or dword [rbx + PyTextIOWrapperObject.t_flags], TW_WRITE_THROUGH
.tc_no_wt:
    ; Check if errors == "strict"
    mov rax, [rbx + PyTextIOWrapperObject.t_errors]
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rel tw_str_strict]
    call ap_strcmp
    test eax, eax
    jnz .tc_classify_enc
    or dword [rbx + PyTextIOWrapperObject.t_flags], TW_STRICT_ERR

.tc_classify_enc:
    mov rdi, [rbx + PyTextIOWrapperObject.t_encoding]
    call tw_classify_encoding
    mov [rbx + PyTextIOWrapperObject.t_fast_enc], eax

    ; If seekable and writable and buffer.tell() != 0, tell stateful encoder (BOM)
    ; Fast encodings (utf-8/ascii/latin-1) are stateless -> skip tell() + encoder!
    test eax, eax
    jnz .tc_ok
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_SEEKABLE
    jz .tc_ok
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    lea rsi, [rel im_n_writable]
    call buf_call_method_0
    ERR_NULL .tc_fail
    mov rdi, rax
    push rdi
    sub rsp, 8
    call obj_is_true            ; err: -1 checked below
    mov rdx, rax
    add rsp, 8
    pop rdi
    push rdx
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rdx
    cmp rdx, -1
    je .tc_fail
    test rdx, rdx
    jz .tc_ok
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    lea rsi, [rel im_n_tell]
    call buf_call_method_0
    ERR_NULL .tc_fail
    mov rdi, rax
    push rdi
    sub rsp, 8
    call obj_as_index           ; err: -1 checked below
    mov rdx, rax
    add rsp, 8
    pop rdi
    push rdx
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rdx
    cmp rdx, -1
    je .tc_fail
    test rdx, rdx
    jz .tc_ok
    mov rdi, rbx
    call tw_get_encoder         ; err: ignore LookupError like lib/_io.py
    ERR_NULL .tc_clear_lookup
    mov rdi, rax
    lea rsi, [rel tw_n_setstate_m]
    mov rdx, V_INT(0)
    call buf_call_method_1      ; err: propagated
    ERR_NULL .tc_fail
    DECREF_V rax, rcx
    jmp .tc_ok
.tc_clear_lookup:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .tc_ok
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.tc_ok:
    xor eax, eax
    pop rbx
    leave
    ret
.tc_fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC tw_configure_inner

;; ============================================================================
;; tw_new_fn(cls, *args, **kwargs) -> uninitialized TextIOWrapper or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_new_fn, 8     ; + 1 push = 16, 16-aligned
    push rbx
    mov qword [gs:ThreadState.kw_names_pending], 0
    test rsi, rsi
    jz .twn_argerr
    mov rbx, [rdi + ARG0]
    V_TEST_PTR rbx, rax
    ja .twn_badtype
    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rel type_type]
    call type_is_subtype
    test eax, eax
    jz .twn_badtype
    mov rdi, rbx
    mov rsi, [rel io_textiowrapper_type]
    call type_is_subtype
    test eax, eax
    jz .twn_badtype
    mov rdi, rbx
    call instance_new
    ERR_NULL .twn_fail
    mov qword [rax + PyTextIOWrapperObject.t_chunk_size], 8192
    pop rbx
    leave
    ret
.twn_badtype:
    SET_EXC exc_TypeError_type, "TextIOWrapper.__new__(X): X is not a subtype of TextIOWrapper"
    jmp .twn_fail
.twn_argerr:
    SET_EXC exc_TypeError_type, "TextIOWrapper.__new__(): not enough arguments"
.twn_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_new_fn

;; ============================================================================
;; TextIOWrapper.__init__(self, buffer, encoding=None, errors=None,
;;                        newline=None, line_buffering=False,
;;                        write_through=False) -> None or 0
;; Fails: 0
;; ============================================================================
TWI_SELF    equ 8
TWI_NL      equ 16
TWI_LB      equ 24
TWI_WT      equ 32
TWI_CFG_TUP equ 40
TWI_KW_WT   equ 56              ; 6 kw out slots (-96=buffer .. -56=write_through)
TWI_KW_LB   equ 64
TWI_KW_NL   equ 72
TWI_KW_ERR  equ 80
TWI_KW_ENC  equ 88
TWI_KW_BUF  equ 96
TWI_FRAME   equ 104             ; + 2 pushes = 120? Wait: 104+16=120 -> use 112!
TWI_FRAME_A equ 112             ; + 2 pushes = 128, 16-aligned
DEF_FUNC_LOCAL tw_init_fn, TWI_FRAME_A
    push rbx
    push r12
    test rsi, rsi
    jz .twi_argerr
    mov rbx, [rdi + ARG0]
    mov [rbp - TWI_SELF], rbx

    ; Zero all 6 arg slots
    xor eax, eax
    mov [rbp - TWI_KW_BUF], rax
    mov [rbp - TWI_KW_ENC], rax
    mov [rbp - TWI_KW_ERR], rax
    mov [rbp - TWI_KW_NL], rax
    mov [rbp - TWI_KW_LB], rax
    mov [rbp - TWI_KW_WT], rax
    mov [rbp - TWI_CFG_TUP], rax

    cmp qword [gs:ThreadState.kw_names_pending], 0
    jne .twi_kw

    ; Positional-only fast path (1..6 args past self)
    cmp rsi, 2
    jl .twi_missing_buf
    cmp rsi, 7
    jg .twi_toomany
    dec rsi
    xor ecx, ecx
.twi_pos_copy:
    cmp rcx, rsi
    jge .twi_have_args
    mov rax, [rdi + rcx*8 + 8]
    mov [rbp - TWI_KW_BUF + rcx*8], rax
    inc rcx
    jmp .twi_pos_copy

.twi_kw:
    lea r12, [rdi + ARG1]
    mov rdi, r12
    dec rsi
    lea rdx, [rel tw_init_kwnames]
    lea rcx, [rbp - TWI_KW_BUF]
    lea r8, [rel tw_kw_init_fn]
    call math_bind_kw_named
    ERR_M1 .twi_fail
    cmp rax, 6
    jg .twi_toomany
    xor ecx, ecx
.twi_kw_fill:
    cmp rcx, rax
    jge .twi_chk_buf_req
    cmp qword [rbp - TWI_KW_BUF + rcx*8], 0
    jne .twi_dup_arg
    mov rdx, [r12 + rcx*8]
    mov [rbp - TWI_KW_BUF + rcx*8], rdx
    inc rcx
    jmp .twi_kw_fill
.twi_chk_buf_req:
    cmp qword [rbp - TWI_KW_BUF], 0
    je .twi_missing_buf

.twi_have_args:
    ; Mark uninitialized during init
    and dword [rbx + PyTextIOWrapperObject.t_flags], ~TW_OK

    ; Validate newline (0 means default None -> TW_NL_NONE)
    mov rdi, [rbp - TWI_KW_NL]
    test rdi, rdi
    jz .twi_nl_def
    call tw_parse_newline
    ERR_M1 .twi_fail
    mov [rbp - TWI_NL], rax
    jmp .twi_chk_lb
.twi_nl_def:
    mov qword [rbp - TWI_NL], TW_NL_NONE

.twi_chk_lb:
    mov rdi, [rbp - TWI_KW_LB]
    test rdi, rdi
    jz .twi_lb_zero
    call obj_is_true
    ERR_M1 .twi_fail
    mov [rbp - TWI_LB], rax
    jmp .twi_chk_wt
.twi_lb_zero:
    mov qword [rbp - TWI_LB], 0

.twi_chk_wt:
    mov rdi, [rbp - TWI_KW_WT]
    test rdi, rdi
    jz .twi_wt_zero
    call obj_is_true
    ERR_M1 .twi_fail
    mov [rbp - TWI_WT], rax
    jmp .twi_resolve_enc
.twi_wt_zero:
    mov qword [rbp - TWI_WT], 0

.twi_resolve_enc:
    ; Resolve & validate (encoding, errors) via _io._resolve_text_config(enc, err)
    ; Returns owned 2-tuple (resolved_encoding_str, resolved_errors_str)
    mov rsi, [rbp - TWI_KW_ENC]
    test rsi, rsi
    jnz .twi_have_enc_val
    LOAD_NONE rsi
.twi_have_enc_val:
    mov rdx, [rbp - TWI_KW_ERR]
    test rdx, rdx
    jnz .twi_have_err_val
    LOAD_NONE rdx
.twi_have_err_val:
    lea rdi, [rel tw_fn_resolve_cfg]
    call tw_call_io_helper_2
    ERR_NULL .twi_fail
    mov [rbp - TWI_CFG_TUP], rax

    ; Reset decoded/snapshot/pending buffers
    mov rdi, rbx
    call tw_reset_decoded
    mov rdi, rbx
    call tw_reset_snapshot
    mov qword [rbx + PyTextIOWrapperObject.t_pending_len], 0

    ; Install t_buffer (INCREF new, DECREF old)
    mov rax, [rbp - TWI_KW_BUF]
    INCREF_V rax, rcx
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    mov [rbx + PyTextIOWrapperObject.t_buffer], rax
    test rdi, rdi
    jz .twi_probe_buf
    DECREF_V rdi, rcx

.twi_probe_buf:
    ; Check seekable and hasattr(buffer, "read1")
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    lea rsi, [rel im_n_seekable]
    call buf_call_method_0
    ERR_NULL .twi_fail_drop_cfg
    mov r12, rax
    mov rdi, r12
    call obj_is_true            ; err: -1 checked below
    push rax
    sub rsp, 8
    mov rdi, r12
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    cmp rax, -1
    je .twi_fail_drop_cfg
    and dword [rbx + PyTextIOWrapperObject.t_flags], ~(TW_SEEKABLE | TW_TELLING | TW_HAS_READ1 | TW_HAS_READ)
    test rax, rax
    jz .twi_chk_read1
    or dword [rbx + PyTextIOWrapperObject.t_flags], (TW_SEEKABLE | TW_TELLING)

.twi_chk_read1:
    lea rdi, [rel tw_n_read1_chk]
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    mov rsi, r12
    call obj_getattr_opt        ; err: cleared if absent
    push rax
    sub rsp, 8
    mov rdi, r12
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .twi_clear_r1_exc
    or dword [rbx + PyTextIOWrapperObject.t_flags], TW_HAS_READ1
    DECREF_V rax, rcx
    jmp .twi_fast_chk
.twi_clear_r1_exc:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .twi_fast_chk
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref

.twi_fast_chk:
    mov rdi, rbx
    mov rsi, [rbx + PyTextIOWrapperObject.t_buffer]
    call tw_check_buf_fast

    ; Apply resolved (encoding, errors, nl_mode, line_buffering, write_through)
    mov rax, [rbp - TWI_CFG_TUP]
    mov r12, [rax + PyTupleObject.ob_item]
    mov rdi, rbx
    mov rsi, [r12]              ; resolved encoding
    mov rdx, [r12 + 8]          ; resolved errors
    mov ecx, [rbp - TWI_NL]
    mov r8d, [rbp - TWI_LB]
    mov r9d, [rbp - TWI_WT]
    call tw_configure_inner
    ERR_M1 .twi_fail_drop_cfg

    mov rdi, [rbp - TWI_CFG_TUP]
    call obj_decref
    or dword [rbx + PyTextIOWrapperObject.t_flags], TW_OK
    RET_NONE
    pop r12
    pop rbx
    leave
    ret

.twi_fail_drop_cfg:
    mov rdi, [rbp - TWI_CFG_TUP]
    test rdi, rdi
    jz .twi_fail
    call obj_decref
    jmp .twi_fail
.twi_dup_arg:
    SET_EXC exc_TypeError_type, "TextIOWrapper() got multiple values for argument"
    jmp .twi_fail
.twi_missing_buf:
    SET_EXC exc_TypeError_type, "TextIOWrapper() missing required argument 'buffer'"
    jmp .twi_fail
.twi_toomany:
    SET_EXC exc_TypeError_type, "TextIOWrapper() takes at most 6 arguments"
    jmp .twi_fail
.twi_argerr:
    SET_EXC exc_TypeError_type, "TextIOWrapper.__init__() missing self"
.twi_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC tw_init_fn

;; ============================================================================
;; TextIOWrapper.reconfigure(self, *, encoding=None, errors=None,
;;                           newline=Ellipsis, line_buffering=None,
;;                           write_through=None) -> None or 0
;; Fails: 0
;; ============================================================================
TWR_SELF    equ 8
TWR_NL      equ 16
TWR_LB      equ 24
TWR_WT      equ 32
TWR_CFG     equ 40
TWR_KW_WT   equ 56              ; 5 kw out slots (-88=encoding .. -56=write_through)
TWR_KW_LB   equ 64
TWR_KW_NL   equ 72
TWR_KW_ERR  equ 80
TWR_KW_ENC  equ 88
TWR_FRAME   equ 96              ; + 2 pushes = 112, 16-aligned
DEF_FUNC_LOCAL tw_reconfigure_fn, TWR_FRAME
    push rbx
    push r12
    test rsi, rsi
    jz .twr_argerr
    mov rbx, [rdi + ARG0]
    mov [rbp - TWR_SELF], rbx

    xor eax, eax
    mov [rbp - TWR_KW_ENC], rax
    mov [rbp - TWR_KW_ERR], rax
    mov [rbp - TWR_KW_NL], rax
    mov [rbp - TWR_KW_LB], rax
    mov [rbp - TWR_KW_WT], rax
    mov [rbp - TWR_CFG], rax

    cmp qword [gs:ThreadState.kw_names_pending], 0
    je .twr_chk_pos0
    lea r12, [rdi + ARG1]
    mov rdi, r12
    dec rsi
    lea rdx, [rel tw_reconf_kwnames]
    lea rcx, [rbp - TWR_KW_ENC]
    lea r8, [rel tw_kw_reconf_fn]
    call math_bind_kw_named
    ERR_M1 .twr_fail
    test rax, rax
    jnz .twr_pos_err
    jmp .twr_validate
.twr_chk_pos0:
    cmp rsi, 1
    jne .twr_pos_err

.twr_validate:
    mov rdi, rbx
    call tw_check_init
    ERR_M1 .twr_fail

    ; Check if newline was provided (not 0 and not Ellipsis)
    mov rax, [rbp - TWR_KW_NL]
    test rax, rax
    jz .twr_nl_keep
    lea rcx, [rel ellipsis_singleton]
    cmp rax, rcx
    je .twr_nl_keep
    jmp .twr_has_nl
.twr_nl_keep:
    mov qword [rbp - TWR_KW_NL], 0
.twr_has_nl:

    ; Check if read already occurred while changing encoding / errors / newline
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_HAS_READ
    jz .twr_chk_nl_val
    mov rax, [rbp - TWR_KW_ENC]
    test rax, rax
    jz .twr_hr_err
    IS_NONE rax
    jne .twr_cant_reconf
.twr_hr_err:
    mov rax, [rbp - TWR_KW_ERR]
    test rax, rax
    jz .twr_hr_nl
    IS_NONE rax
    jne .twr_cant_reconf
.twr_hr_nl:
    cmp qword [rbp - TWR_KW_NL], 0
    jne .twr_cant_reconf

.twr_chk_nl_val:
    mov rdi, [rbp - TWR_KW_NL]
    test rdi, rdi
    jz .twr_keep_nl_mode
    call tw_parse_newline
    ERR_M1 .twr_fail
    mov [rbp - TWR_NL], rax
    jmp .twr_chk_lb
.twr_keep_nl_mode:
    mov eax, [rbx + PyTextIOWrapperObject.t_nl_mode]
    mov [rbp - TWR_NL], rax

.twr_chk_lb:
    mov rax, [rbp - TWR_KW_LB]
    test rax, rax
    jz .twr_keep_lb
    IS_NONE rax
    je .twr_keep_lb
    mov rdi, rax
    call obj_as_index
    ERR_M1 .twr_fail
    mov rcx, -0x80000000
    cmp rax, rcx
    jl .twr_int_ovf
    mov ecx, 0x7fffffff
    cmp rax, rcx
    jg .twr_int_ovf
    xor ecx, ecx
    test rax, rax
    setnz cl
    mov [rbp - TWR_LB], rcx
    jmp .twr_chk_wt
.twr_keep_lb:
    xor eax, eax
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_LINE_BUF
    setnz al
    mov [rbp - TWR_LB], rax

.twr_chk_wt:
    mov rax, [rbp - TWR_KW_WT]
    test rax, rax
    jz .twr_keep_wt
    IS_NONE rax
    je .twr_keep_wt
    mov rdi, rax
    call obj_as_index
    ERR_M1 .twr_fail
    mov rcx, -0x80000000
    cmp rax, rcx
    jl .twr_int_ovf
    mov ecx, 0x7fffffff
    cmp rax, rcx
    jg .twr_int_ovf
    xor ecx, ecx
    test rax, rax
    setnz cl
    mov [rbp - TWR_WT], rcx
    jmp .twr_resolve_enc
.twr_keep_wt:
    xor eax, eax
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_WRITE_THROUGH
    setnz al
    mov [rbp - TWR_WT], rax

.twr_resolve_enc:
    ; If errors is None/omitted: keep old errors if encoding is None/omitted, else "strict"
    mov rsi, [rbp - TWR_KW_ENC]
    mov rdx, [rbp - TWR_KW_ERR]
    test rsi, rsi
    jz .twr_enc_omitted
    IS_NONE rsi
    je .twr_enc_omitted
    ; New encoding specified
    test rdx, rdx
    jnz .twr_chk_err_none
    LOAD_NONE rdx               ; helper turns None -> "strict"
    jmp .twr_call_res
.twr_chk_err_none:
    jmp .twr_call_res
.twr_enc_omitted:
    mov rsi, [rbx + PyTextIOWrapperObject.t_encoding]
    test rdx, rdx
    jz .twr_keep_err
    IS_NONE rdx
    jne .twr_call_res
.twr_keep_err:
    mov rdx, [rbx + PyTextIOWrapperObject.t_errors]
.twr_call_res:
    lea rdi, [rel tw_fn_resolve_reconf]
    call tw_call_io_helper_2
    ERR_NULL .twr_fail
    mov [rbp - TWR_CFG], rax

    ; Flush before reconfiguring
    mov rdi, rbx
    lea rsi, [rel im_n_flush]
    call buf_call_method_0
    ERR_NULL .twr_drop_cfg
    DECREF_V rax, rcx

    mov rax, [rbp - TWR_CFG]
    mov r12, [rax + PyTupleObject.ob_item]
    mov rdi, rbx
    mov rsi, [r12]
    mov rdx, [r12 + 8]
    mov ecx, [rbp - TWR_NL]
    mov r8d, [rbp - TWR_LB]
    mov r9d, [rbp - TWR_WT]
    call tw_configure_inner
    ERR_M1 .twr_drop_cfg
    mov rdi, [rbp - TWR_CFG]
    call obj_decref
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.twr_drop_cfg:
    mov rdi, [rbp - TWR_CFG]
    call obj_decref
    jmp .twr_fail
.twr_cant_reconf:
    mov rdi, [rel io_unsupported_type]
    lea rsi, [rel tw_msg_reconf_read]
    call set_exception
    jmp .twr_fail
.twr_int_ovf:
    lea rdi, [rel exc_OverflowError_type]
    lea rsi, [rel tw_msg_int_ovf]
    call set_exception
    jmp .twr_fail
.twr_pos_err:
    SET_EXC exc_TypeError_type, "reconfigure() takes no positional arguments"
    jmp .twr_fail
.twr_argerr:
    SET_EXC exc_TypeError_type, "reconfigure() missing self"
.twr_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC tw_reconfigure_fn

;; ============================================================================
;; TextIOWrapper.write(self, s) -> int or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_write_fn, 16  ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    NO_KEYWORDS_RET "write() takes no keyword arguments", .twwf_fail
    cmp rsi, 2
    jne .twwf_arity
    mov rbx, [rdi + ARG0]
    mov r12, [rdi + ARG1]

    ; Fast path: exact str check (accepts str subclasses via slow check)
    V_TEST_PTR r12, rax
    ja .twwf_bad_str
    mov rax, [r12 + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .twwf_go
    mov rdi, rax
    lea rsi, [rel str_type]
    call type_is_subtype
    test eax, eax
    jz .twwf_bad_str
.twwf_go:
    mov rdi, rbx
    lea rsi, [r12 + PyStrObject.data]
    mov rdx, [r12 + PyStrObject.ob_size]
    mov rcx, [r12 + PyStrObject.ob_length]
    mov r8, r12
    call textiowrapper_write_utf8
    ERR_M1 .twwf_fail
    V_PACK_I64 rax, rcx
    pop r12
    pop rbx
    leave
    ret
.twwf_bad_str:
    ; Check init and closed first? In CPython write(123) on closed raises ValueError
    ; or TypeError depending on order; lib/_io.py checks init -> closed -> str!
    mov rdi, rbx
    call tw_check_detached
    ERR_NULL .twwf_fail
    mov rdi, rbx
    call tw_buffer_is_closed
    ERR_M1 .twwf_fail
    test eax, eax
    jnz .twwf_closed
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel tw_msg_str_expected]
    call set_exception
    jmp .twwf_fail
.twwf_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel tw_msg_closed_op]
    call set_exception
    jmp .twwf_fail
.twwf_arity:
    SET_EXC exc_TypeError_type, "write() takes exactly one argument"
.twwf_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC tw_write_fn

;; ============================================================================
;; TextIOWrapper.read(self, size=None) -> str or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_read_fn, 16   ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    NO_KEYWORDS_RET "read() takes no keyword arguments", .twrd_fail
    cmp rsi, 1
    jl .twrd_arity
    cmp rsi, 2
    jg .twrd_arity
    mov rbx, [rdi + ARG0]
    mov r12, -1
    cmp rsi, 2
    jne .twrd_go
    mov rdi, [rdi + ARG1]
    call tw_parse_size_or_none  ; err: -2 + pending checked below
    cmp rax, -2
    jne .twrd_set_sz
    cmp qword [gs:ThreadState.current_exception], 0
    jne .twrd_fail
.twrd_set_sz:
    mov r12, rax
.twrd_go:
    mov rdi, rbx
    mov rsi, r12
    call tw_read_core
    ERR_NULL .twrd_fail
    pop r12
    pop rbx
    leave
    ret
.twrd_arity:
    SET_EXC exc_TypeError_type, "read() takes at most 1 argument"
.twrd_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC tw_read_fn

;; ============================================================================
;; TextIOWrapper.readline(self, size=None) -> str or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_readline_fn, 16 ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    NO_KEYWORDS_RET "readline() takes no keyword arguments", .twrl_fail
    cmp rsi, 1
    jl .twrl_arity
    cmp rsi, 2
    jg .twrl_arity
    mov rbx, [rdi + ARG0]
    mov r12, -1
    cmp rsi, 2
    jne .twrl_check
    mov rdi, [rdi + ARG1]
    IS_NONE rdi
    je .twrl_check
    call obj_as_index
    ERR_M1 .twrl_fail
    mov r12, rax
.twrl_check:
    mov rdi, rbx
    call tw_check_detached
    ERR_NULL .twrl_fail
    mov rdi, rbx
    call tw_buffer_is_closed
    ERR_M1 .twrl_fail
    test eax, eax
    jnz .twrl_closed
    mov rdi, rbx
    mov rsi, r12
    call tw_readline_core
    ERR_NULL .twrl_fail
    pop r12
    pop rbx
    leave
    ret
.twrl_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel tw_msg_closed_read_t]
    call set_exception
    jmp .twrl_fail
.twrl_arity:
    SET_EXC exc_TypeError_type, "readline() takes at most 1 argument"
.twrl_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC tw_readline_fn

;; ============================================================================
;; TextIOWrapper tp_iter / tp_iternext / __iter__ / __next__
;; ============================================================================
;; tw_tp_iter(rdi = self) -> rax = owned self or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_tp_iter, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call tw_check_detached
    ERR_NULL .tti_fail
    mov rdi, rbx
    call tw_buffer_is_closed
    ERR_M1 .tti_fail
    test eax, eax
    jnz .tti_closed
    INCREF rbx
    mov rax, rbx
    pop rbx
    leave
    ret
.tti_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel tw_msg_closed_op]
    call set_exception
.tti_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_tp_iter

;; ============================================================================
;; tw_iter_fn(rdi = args, rsi = nargs) -> rax = self or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_iter_fn, 8    ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "__iter__() takes no keyword arguments", .tif_fail
    cmp rsi, 1
    jne .tif_arity
    mov rdi, [rdi + ARG0]
    call tw_tp_iter
    ERR_NULL .tif_fail
    pop rbx
    leave
    ret
.tif_arity:
    SET_EXC exc_TypeError_type, "__iter__() takes no arguments"
.tif_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_iter_fn

;; ============================================================================
;; tw_tp_iternext(rdi = self) -> rax = owned str, or 0 (EOF or error)
;; Fails: 0?
;; Ultra-fast tp_iternext slot called directly by FOR_ITER!
;; Disables telling during iteration and restores telling=seekable on EOF.
;; ============================================================================
DEF_FUNC_LOCAL tw_tp_iternext, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi

    ; Check exact TextIOWrapper; subclasses delegate to self.readline()
    mov rax, [rbx + PyObject.ob_type]
    cmp rax, [rel io_textiowrapper_type]
    jne .ttn_subclass

    ; Disable telling during iteration
    and dword [rbx + PyTextIOWrapperObject.t_flags], ~TW_TELLING

    ; Fast open check: if t_dec_str is non-empty and unconsumed, stream was open!
    ; (Still verify TW_OK and buffer not closed when buffer is empty or detached.)
    mov rcx, [rbx + PyTextIOWrapperObject.t_dec_str]
    test rcx, rcx
    jz .ttn_chk_open
    mov rdx, [rbx + PyTextIOWrapperObject.t_dec_bpos]
    cmp rdx, [rcx + PyStrObject.ob_size]
    jge .ttn_chk_open
    ; Verify not closed on fast FileIO in 2 instructions if fast buf!
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_FAST_BUF
    jz .ttn_chk_open
    mov rax, [rbx + PyTextIOWrapperObject.t_buffer]
    test rax, rax
    jz .ttn_chk_open
    mov rdx, [rax + PyBufferedObject.b_raw]
    test rdx, rdx
    jz .ttn_chk_open
    test dword [rax + PyBufferedObject.b_flags], BUF_FAST_FILEIO
    jz .ttn_chk_open
    test qword [rdx + PyFileIOObject.fio_flags], FIO_OPEN
    jnz .ttn_call_rl

.ttn_chk_open:
    mov rdi, rbx
    call tw_check_detached
    ERR_NULL .ttn_fail
    mov rdi, rbx
    call tw_buffer_is_closed
    ERR_M1 .ttn_fail
    test eax, eax
    jnz .ttn_closed

.ttn_call_rl:
    mov rdi, rbx
    mov rsi, -1
    call tw_readline_core
    ERR_NULL .ttn_fail
    cmp qword [rax + PyStrObject.ob_size], 0
    je .ttn_eof
    pop rbx
    leave
    ret

.ttn_eof:
    mov rdi, rax
    call obj_decref
    mov rdi, rbx
    call tw_reset_snapshot
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_SEEKABLE
    jz .ttn_ret_eof
    or dword [rbx + PyTextIOWrapperObject.t_flags], TW_TELLING
.ttn_ret_eof:
    RET_NULL
    pop rbx
    leave
    ret

.ttn_subclass:
    and dword [rbx + PyTextIOWrapperObject.t_flags], ~TW_TELLING
    mov rdi, rbx
    lea rsi, [rel tw_n_readline]
    call dunder_call_1
    ERR_NULL .ttn_fail
    mov rdx, rax
    push rdx
    sub rsp, 8
    mov rdi, rdx
    call obj_is_true            ; err: -1 checked below
    mov rcx, rax
    add rsp, 8
    pop rdx
    cmp rcx, -1
    je .ttn_sub_drop
    test rcx, rcx
    jz .ttn_sub_eof
    mov rax, rdx
    pop rbx
    leave
    ret
.ttn_sub_eof:
    mov rdi, rdx
    DECREF_V rdi, rcx
    mov rdi, rbx
    call tw_reset_snapshot
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_SEEKABLE
    jz .ttn_ret_eof
    or dword [rbx + PyTextIOWrapperObject.t_flags], TW_TELLING
    jmp .ttn_ret_eof
.ttn_sub_drop:
    mov rdi, rdx
    DECREF_V rdi, rcx
    jmp .ttn_fail

.ttn_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel tw_msg_closed_read_t]
    call set_exception
.ttn_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_tp_iternext

;; ============================================================================
;; tw_next_fn(rdi = args, rsi = nargs) -> rax = str or 0 (raises StopIteration)
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_next_fn, 8    ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "__next__() takes no keyword arguments", .tnf_fail
    cmp rsi, 1
    jne .tnf_arity
    mov rdi, [rdi + ARG0]
    call tw_tp_iternext
    ERR_PENDING .tnf_fail
    test rax, rax
    jz .tnf_stop
    pop rbx
    leave
    ret
.tnf_stop:
    SET_EXC exc_StopIteration_type, ""
    jmp .tnf_fail
.tnf_arity:
    SET_EXC exc_TypeError_type, "__next__() takes no arguments"
.tnf_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_next_fn

;; ============================================================================
;; TextIOWrapper.tell(self) -> int cookie or 0
;; Fails: 0
;; Packs 5-limb 64-bit cookie (position, dec_flags, bytes_fed, chars_to_skip,
;; need_eof) via int_from_limbs, with O(1) fast path when chars_to_skip == 0.
;; ============================================================================
TTL_SELF    equ 8
TTL_POS     equ 16
TTL_SAVED   equ 24
TTL_SKIP    equ 32
TTL_S_POS   equ 40
TTL_S_FLG   equ 48
TTL_BFED    equ 56
TTL_CDEC    equ 64
TTL_EOF     equ 72
TTL_IDX     equ 80
TTL_TUP     equ 88
TTL_LIMBS   equ 136             ; 5 qwords (40 bytes at -136..-96)
TTL_FRAME   equ 144             ; + 2 pushes = 160, 16-aligned
DEF_FUNC_LOCAL tw_tell_fn, TTL_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "tell() takes no keyword arguments", .ttl_fail
    cmp rsi, 1
    jne .ttl_arity
    mov rbx, [rdi + ARG0]
    mov [rbp - TTL_SELF], rbx

    mov rdi, rbx
    call tw_check_detached
    ERR_NULL .ttl_fail
    mov rdi, rbx
    call tw_buffer_is_closed
    ERR_M1 .ttl_fail
    test eax, eax
    jnz .ttl_closed
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_SEEKABLE
    jz .ttl_not_seekable
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_TELLING
    jz .ttl_not_telling

    ; self.flush()
    mov rdi, rbx
    lea rsi, [rel im_n_flush]
    call buf_call_method_0
    ERR_NULL .ttl_fail
    DECREF_V rax, rcx

    ; position = self.buffer.tell()
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    lea rsi, [rel im_n_tell]
    call buf_call_method_0
    ERR_NULL .ttl_fail
    mov r12, rax
    mov rdi, r12
    call obj_as_index
    ERR_M1 .ttl_drop_pos
    mov [rbp - TTL_POS], rax
    mov rdi, r12
    DECREF_V rdi, rcx

    ; If no snapshot active, return position directly!
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_HAS_SNAPSHOT
    jz .ttl_ret_pos

    ; position -= len(snapshot_b)
    mov rcx, [rbx + PyTextIOWrapperObject.t_snapshot_b]
    mov rax, [rbp - TTL_POS]
    test rcx, rcx
    jz .ttl_chk_skip
    sub rax, [rcx + PyBytesObject.ob_size]
    mov [rbp - TTL_POS], rax

.ttl_chk_skip:
    mov rax, [rbx + PyTextIOWrapperObject.t_dec_pos]
    test rax, rax
    jz .ttl_ret_pos             ; chars_to_skip == 0 -> plain position!
    mov [rbp - TTL_SKIP], rax

    ; Materialize decoder and replay byte-by-byte from snapshot
    mov rdi, rbx
    call tw_materialize_decoder
    ERR_NULL .ttl_fail

    ; saved_state = decoder.getstate()
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    lea rsi, [rel tw_n_getstate_m]
    call buf_call_method_0
    ERR_NULL .ttl_fail
    mov [rbp - TTL_SAVED], rax

    ; decoder.setstate((b"", dec_flags))
    mov edi, 2
    call tuple_new
    mov [rbp - TTL_TUP], rax
    xor edi, edi
    call bytes_new
    mov rcx, [rbp - TTL_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx], rax
    mov rax, [rbx + PyTextIOWrapperObject.t_snapshot_flg]
    V_PACK_I64 rax, r8
    mov [rdx + 8], rax
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    lea rsi, [rel tw_n_setstate_m]
    mov rdx, [rbp - TTL_TUP]
    call buf_call_method_1      ; err: restore saved_state on failure
    push rax
    sub rsp, 8
    mov rdi, [rbp - TTL_TUP]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .ttl_restore_fail
    DECREF_V rax, rcx

    mov rax, [rbp - TTL_POS]
    mov [rbp - TTL_S_POS], rax
    mov rax, [rbx + PyTextIOWrapperObject.t_snapshot_flg]
    mov [rbp - TTL_S_FLG], rax
    mov qword [rbp - TTL_BFED], 0
    mov qword [rbp - TTL_CDEC], 0
    mov qword [rbp - TTL_EOF], 0
    mov qword [rbp - TTL_IDX], 0

.ttl_replay_loop:
    mov r12, [rbx + PyTextIOWrapperObject.t_snapshot_b]
    test r12, r12
    jz .ttl_replay_eof
    mov rcx, [rbp - TTL_IDX]
    cmp rcx, [r12 + PyBytesObject.ob_size]
    jge .ttl_replay_eof

    inc qword [rbp - TTL_BFED]
    lea rdi, [r12 + PyBytesObject.data + rcx]
    mov esi, 1
    call bytes_from_data
    mov [rbp - TTL_TUP], rax    ; 1-byte chunk
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    lea rsi, [rel tw_n_decode_m]
    mov rdx, rax
    call buf_call_method_1      ; err: checked after decref
    mov r12, rax
    mov rdi, [rbp - TTL_TUP]
    call obj_decref
    test r12, r12
    jz .ttl_restore_fail
    mov rax, [r12 + PyStrObject.ob_length]
    add [rbp - TTL_CDEC], rax
    mov rdi, r12
    call obj_decref

    ; dec_buffer, dec_flags = decoder.getstate()
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    lea rsi, [rel tw_n_getstate_m]
    call buf_call_method_0
    ERR_NULL .ttl_restore_fail
    mov r12, rax
    mov rdx, [r12 + PyTupleObject.ob_item]
    mov r8, [rdx]               ; dec_buffer
    cmp qword [r8 + PyBytesObject.ob_size], 0
    jne .ttl_drop_gs
    mov rax, [rbp - TTL_CDEC]
    cmp rax, [rbp - TTL_SKIP]
    jg .ttl_drop_gs
    ; Clean boundary: advance start_pos and reset counters
    mov rdi, [rdx + 8]
    call obj_as_index
    ERR_M1 .ttl_drop_gs_fail
    mov [rbp - TTL_S_FLG], rax
    mov rax, [rbp - TTL_BFED]
    add [rbp - TTL_S_POS], rax
    mov rax, [rbp - TTL_CDEC]
    sub [rbp - TTL_SKIP], rax
    mov qword [rbp - TTL_BFED], 0
    mov qword [rbp - TTL_CDEC], 0
.ttl_drop_gs:
    mov rdi, r12
    call obj_decref

    mov rax, [rbp - TTL_CDEC]
    cmp rax, [rbp - TTL_SKIP]
    jge .ttl_pack_cookie
    inc qword [rbp - TTL_IDX]
    jmp .ttl_replay_loop
.ttl_drop_gs_fail:
    mov rdi, r12
    call obj_decref
    jmp .ttl_restore_fail

.ttl_replay_eof:
    ; Snapshot ran out before chars_to_skip reached -> feed final=True
    xor edi, edi
    call bytes_new
    mov [rbp - TTL_TUP], rax
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    lea rsi, [rel tw_n_decode_m]
    mov rdx, rax
    lea rcx, [rel bool_true]
    call buf_call_method_2      ; err: checked after decref
    mov r12, rax
    mov rdi, [rbp - TTL_TUP]
    call obj_decref
    test r12, r12
    jz .ttl_restore_fail
    mov rax, [r12 + PyStrObject.ob_length]
    add [rbp - TTL_CDEC], rax
    mov rdi, r12
    call obj_decref
    mov qword [rbp - TTL_EOF], 1
    mov rax, [rbp - TTL_CDEC]
    cmp rax, [rbp - TTL_SKIP]
    jl .ttl_cant_reconstruct

.ttl_pack_cookie:
    ; Restore saved_state before returning cookie
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    lea rsi, [rel tw_n_setstate_m]
    mov rdx, [rbp - TTL_SAVED]
    call buf_call_method_1      ; err: checked after decref
    mov r12, rax
    mov rdi, [rbp - TTL_SAVED]
    DECREF_V rdi, rcx
    test r12, r12
    jz .ttl_fail
    DECREF_V r12, rcx

    ; Build 5-limb cookie: [start_pos, start_flags, bytes_fed, chars_to_skip, need_eof]
    mov rax, [rbp - TTL_S_POS]
    mov [rbp - TTL_LIMBS], rax
    mov rax, [rbp - TTL_S_FLG]
    mov [rbp - TTL_LIMBS + 8], rax
    mov rax, [rbp - TTL_BFED]
    mov [rbp - TTL_LIMBS + 16], rax
    mov rax, [rbp - TTL_SKIP]
    mov [rbp - TTL_LIMBS + 24], rax
    mov rax, [rbp - TTL_EOF]
    mov [rbp - TTL_LIMBS + 32], rax
    lea rdi, [rbp - TTL_LIMBS]
    mov esi, 5
    call int_from_limbs
    pop r12
    pop rbx
    leave
    ret

.ttl_cant_reconstruct:
    lea rdi, [rel exc_OSError_type]
    lea rsi, [rel tw_msg_cant_reconstruct]
    call set_exception
.ttl_restore_fail:
    call exc_fetch
    push rax
    sub rsp, 8
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    lea rsi, [rel tw_n_setstate_m]
    mov rdx, [rbp - TTL_SAVED]
    call buf_call_method_1      ; err: ignored while restoring original exc
    ERR_NULL .ttl_rf_clr
    DECREF_V rax, rcx
    jmp .ttl_rf_done
.ttl_rf_clr:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ttl_rf_done
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.ttl_rf_done:
    mov rdi, [rbp - TTL_SAVED]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rdi
    call exc_restore
    jmp .ttl_fail

.ttl_ret_pos:
    mov rax, [rbp - TTL_POS]
    V_PACK_I64 rax, rcx
    pop r12
    pop rbx
    leave
    ret
.ttl_drop_pos:
    mov rdi, r12
    DECREF_V rdi, rcx
    jmp .ttl_fail
.ttl_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel tw_msg_closed_op]
    call set_exception
    jmp .ttl_fail
.ttl_not_seekable:
    mov rdi, [rel io_unsupported_type]
    lea rsi, [rel tw_msg_not_seekable]
    call set_exception
    jmp .ttl_fail
.ttl_not_telling:
    lea rdi, [rel exc_OSError_type]
    lea rsi, [rel tw_msg_telling_off]
    call set_exception
    jmp .ttl_fail
.ttl_arity:
    SET_EXC exc_TypeError_type, "tell() takes no arguments"
.ttl_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC tw_tell_fn

;; ============================================================================
;; tw_reset_encoder_pos(rdi = self, rsi = position_nonzero) -> rax = 0 ok, -1 err
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL tw_reset_encoder_pos, 16 ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi                ; 1 if position != 0, else 0
    mov rdi, [rbx + PyTextIOWrapperObject.t_encoder]
    test rdi, rdi
    jz .trep_no_enc
    test r12, r12
    jz .trep_reset
    lea rsi, [rel tw_n_setstate_m]
    mov rdx, V_INT(0)
    call buf_call_method_1
    ERR_NULL .trep_fail
    DECREF_V rax, rcx
    jmp .trep_ok
.trep_reset:
    lea rsi, [rel tw_n_reset_m]
    call buf_call_method_0
    ERR_NULL .trep_fail
    DECREF_V rax, rcx
    jmp .trep_ok

.trep_no_enc:
    test r12, r12
    jz .trep_ok
    ; Only non-fast (stateful) encodings need an encoder created on seek > 0
    cmp dword [rbx + PyTextIOWrapperObject.t_fast_enc], 0
    jne .trep_ok
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    lea rsi, [rel im_n_writable]
    call buf_call_method_0
    ERR_NULL .trep_fail
    mov r12, rax
    mov rdi, r12
    call obj_is_true            ; err: -1 checked below
    push rax
    sub rsp, 8
    mov rdi, r12
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    cmp rax, -1
    je .trep_fail
    test rax, rax
    jz .trep_ok
    mov rdi, rbx
    call tw_get_encoder         ; err: ignore LookupError
    ERR_NULL .trep_clr_lookup
    mov rdi, rax
    lea rsi, [rel tw_n_setstate_m]
    mov rdx, V_INT(0)
    call buf_call_method_1
    ERR_NULL .trep_fail
    DECREF_V rax, rcx
    jmp .trep_ok
.trep_clr_lookup:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .trep_ok
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.trep_ok:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.trep_fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC tw_reset_encoder_pos

;; ============================================================================
;; TextIOWrapper.seek(self, cookie, whence=0) -> int or 0
;; Fails: 0
;; ============================================================================
TSK_SELF   equ 8
TSK_COOKIE equ 16               ; original cookie Value (borrowed or owned if whence==1)
TSK_WH     equ 24
TSK_OWN    equ 32               ; 1 if TSK_COOKIE is owned (from tell())
TSK_TUP    equ 40
TSK_CHUNK  equ 48
TSK_LIMBS  equ 96               ; 5 qwords: pos, flags, feed, skip, need_eof (-96..-56)
TSK_FRAME  equ 104              ; + 2 pushes = 120? Use 112!
TSK_FRAME_A equ 112             ; + 2 pushes = 128, 16-aligned
DEF_FUNC_LOCAL tw_seek_fn, TSK_FRAME_A
    push rbx
    push r12
    NO_KEYWORDS_RET "seek() takes no keyword arguments", .tsk_fail
    cmp rsi, 2
    jl .tsk_arity
    cmp rsi, 3
    jg .tsk_arity
    mov rbx, [rdi + ARG0]
    mov [rbp - TSK_SELF], rbx
    mov rax, [rdi + ARG1]
    mov [rbp - TSK_COOKIE], rax
    mov qword [rbp - TSK_OWN], 0
    mov qword [rbp - TSK_WH], 0
    cmp rsi, 3
    jne .tsk_check
    mov rdi, [rdi + ARG2]
    call obj_as_index
    ERR_M1 .tsk_fail
    mov [rbp - TSK_WH], rax

.tsk_check:
    mov rdi, rbx
    call tw_check_detached
    ERR_NULL .tsk_fail
    mov rdi, rbx
    call tw_buffer_is_closed
    ERR_M1 .tsk_fail
    test eax, eax
    jnz .tsk_closed
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_SEEKABLE
    jz .tsk_not_seekable

    mov rcx, [rbp - TSK_WH]
    cmp rcx, 1
    je .tsk_cur
    cmp rcx, 2
    je .tsk_end
    test rcx, rcx
    jnz .tsk_bad_whence
    jmp .tsk_abs

.tsk_cur:
    ; whence == SEEK_CUR: cookie must be 0
    mov rdi, [rbp - TSK_COOKIE]
    call obj_as_index
    ERR_M1 .tsk_fail
    test rax, rax
    jnz .tsk_nonzero_cur
    mov rdi, rbx
    lea rsi, [rel im_n_tell]
    call buf_call_method_0
    ERR_NULL .tsk_fail
    mov [rbp - TSK_COOKIE], rax
    mov qword [rbp - TSK_OWN], 1
    jmp .tsk_abs

.tsk_end:
    ; whence == SEEK_END: cookie must be 0
    mov rdi, [rbp - TSK_COOKIE]
    call obj_as_index
    ERR_M1 .tsk_fail
    test rax, rax
    jnz .tsk_nonzero_end
    mov rdi, rbx
    lea rsi, [rel im_n_flush]
    call buf_call_method_0
    ERR_NULL .tsk_fail
    DECREF_V rax, rcx
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    lea rsi, [rel im_n_seek]
    mov rdx, V_INT(0)
    mov rcx, V_INT(2)
    call buf_call_method_2      ; err: checked after decref
    ERR_NULL .tsk_fail
    mov r12, rax                ; position Value
    mov rdi, rbx
    call tw_reset_decoded
    mov rdi, rbx
    call tw_reset_snapshot
    mov byte [rbx + PyTextIOWrapperObject.t_utf8_clen], 0
    mov byte [rbx + PyTextIOWrapperObject.t_pending_cr], 0
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    test rdi, rdi
    jz .tsk_end_enc
    lea rsi, [rel tw_n_reset_m]
    call buf_call_method_0
    ERR_NULL .tsk_end_drop
    DECREF_V rax, rcx
.tsk_end_enc:
    mov rdi, r12
    call obj_is_true            ; err: -1 checked below
    cmp rax, -1
    je .tsk_end_drop
    mov rdi, rbx
    mov rsi, rax
    call tw_reset_encoder_pos
    ERR_M1 .tsk_end_drop
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.tsk_end_drop:
    mov rdi, r12
    DECREF_V rdi, rcx
    jmp .tsk_fail

.tsk_abs:
    ; Unpack TSK_COOKIE into 5 limbs (reject negative)
    xor eax, eax
    mov [rbp - TSK_LIMBS], rax
    mov [rbp - TSK_LIMBS + 8], rax
    mov [rbp - TSK_LIMBS + 16], rax
    mov [rbp - TSK_LIMBS + 24], rax
    mov [rbp - TSK_LIMBS + 32], rax

    mov r12, [rbp - TSK_COOKIE]
    V_IS_INT r12, rax
    jae .tsk_unpack_imm
    V_TEST_PTR r12, rax
    ja .tsk_bad_cookie_idx
    mov rax, [r12 + PyObject.ob_type]
    IS_TYPE rax, int_type
    je .tsk_unpack_heap
    mov rdi, rax
    lea rsi, [rel int_type]
    call type_is_subtype
    test eax, eax
    jnz .tsk_unpack_heap
.tsk_bad_cookie_idx:
    mov rdi, r12
    call obj_as_index
    ERR_M1 .tsk_fail_own
    test rax, rax
    js .tsk_neg_seek
    mov [rbp - TSK_LIMBS], rax
    jmp .tsk_do_abs

.tsk_unpack_imm:
    mov rax, r12
    V_TO_I64 rax
    test rax, rax
    js .tsk_neg_seek
    mov [rbp - TSK_LIMBS], rax
    jmp .tsk_do_abs

.tsk_unpack_heap:
    movsxd rcx, dword [r12 + PyIntObject.size]
    test rcx, rcx
    js .tsk_neg_seek
    jz .tsk_do_abs
    INT_OBJ_LIMBS rdx, r12
    cmp rcx, 5
    jle .tsk_copy_limbs
    mov ecx, 5
.tsk_copy_limbs:
    xor eax, eax
.tsk_cl_lp:
    cmp rax, rcx
    jge .tsk_do_abs
    mov r8, [rdx + rax*8]
    mov [rbp - TSK_LIMBS + rax*8], r8
    inc rax
    jmp .tsk_cl_lp

.tsk_do_abs:
    ; self.flush()
    mov rdi, rbx
    lea rsi, [rel im_n_flush]
    call buf_call_method_0
    ERR_NULL .tsk_fail_own
    DECREF_V rax, rcx

    ; self.buffer.seek(start_pos)
    mov rdx, [rbp - TSK_LIMBS]
    V_PACK_I64 rdx, rcx
    push rdx
    sub rsp, 8
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    lea rsi, [rel im_n_seek]
    call buf_call_method_1      ; err: checked after decref
    mov r12, rax
    add rsp, 8
    pop rcx
    DECREF_V rcx, rdx
    test r12, r12
    jz .tsk_fail_own
    DECREF_V r12, rcx

    mov rdi, rbx
    call tw_reset_decoded
    mov rdi, rbx
    call tw_reset_snapshot
    mov byte [rbx + PyTextIOWrapperObject.t_utf8_clen], 0
    mov byte [rbx + PyTextIOWrapperObject.t_pending_cr], 0

    ; Check if cookie == 0
    mov rax, [rbp - TSK_LIMBS]
    or rax, [rbp - TSK_LIMBS + 8]
    or rax, [rbp - TSK_LIMBS + 16]
    or rax, [rbp - TSK_LIMBS + 24]
    or rax, [rbp - TSK_LIMBS + 32]
    test rax, rax
    jnz .tsk_nonzero_cookie

    ; cookie == 0: reset decoder if present
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    test rdi, rdi
    jz .tsk_after_dec
    lea rsi, [rel tw_n_reset_m]
    call buf_call_method_0
    ERR_NULL .tsk_fail_own
    DECREF_V rax, rcx
    jmp .tsk_after_dec

.tsk_nonzero_cookie:
    ; If decoder present or dec_flags != 0 or chars_to_skip != 0 -> restore decoder state
    cmp qword [rbx + PyTextIOWrapperObject.t_decoder], 0
    jne .tsk_restore_dec
    mov rax, [rbp - TSK_LIMBS + 8]
    or rax, [rbp - TSK_LIMBS + 24]
    test rax, rax
    jz .tsk_after_dec

.tsk_restore_dec:
    mov rdi, rbx
    call tw_materialize_decoder
    ERR_NULL .tsk_fail_own
    mov edi, 2
    call tuple_new
    mov [rbp - TSK_TUP], rax
    xor edi, edi
    call bytes_new
    mov rcx, [rbp - TSK_TUP]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx], rax
    mov rax, [rbp - TSK_LIMBS + 8]
    V_PACK_I64 rax, r8
    mov [rdx + 8], rax
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    lea rsi, [rel tw_n_setstate_m]
    mov rdx, [rbp - TSK_TUP]
    call buf_call_method_1      ; err: checked after decref
    mov r12, rax
    mov rdi, [rbp - TSK_TUP]
    call obj_decref
    test r12, r12
    jz .tsk_fail_own
    DECREF_V r12, rcx

    ; Set snapshot = (dec_flags, b"")
    xor edi, edi
    call bytes_new
    mov [rbx + PyTextIOWrapperObject.t_snapshot_b], rax
    mov rax, [rbp - TSK_LIMBS + 8]
    mov [rbx + PyTextIOWrapperObject.t_snapshot_flg], rax
    or dword [rbx + PyTextIOWrapperObject.t_flags], TW_HAS_SNAPSHOT

    ; If chars_to_skip > 0: feed bytes_to_feed and skip chars_to_skip!
    cmp qword [rbp - TSK_LIMBS + 24], 0
    je .tsk_after_dec
    mov rdx, [rbp - TSK_LIMBS + 16]
    V_PACK_I64 rdx, rcx
    push rdx
    sub rsp, 8
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    lea rsi, [rel im_n_read]
    call buf_call_method_1      ; err: checked after decref
    mov [rbp - TSK_CHUNK], rax
    add rsp, 8
    pop rcx
    DECREF_V rcx, rdx
    cmp qword [rbp - TSK_CHUNK], 0
    je .tsk_fail_own

    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    lea rsi, [rel tw_n_decode_m]
    mov rdx, [rbp - TSK_CHUNK]
    lea rcx, [rel bool_false]
    cmp qword [rbp - TSK_LIMBS + 32], 0
    je .tsk_feed_dec
    lea rcx, [rel bool_true]
.tsk_feed_dec:
    call buf_call_method_2      ; err: checked after decref
    ERR_NULL .tsk_drop_chunk
    mov r12, rax
    mov rdi, rbx
    call tw_reset_decoded
    mov [rbx + PyTextIOWrapperObject.t_dec_str], r12
    mov rdi, rbx
    call tw_reset_snapshot
    mov rax, [rbp - TSK_CHUNK]
    mov [rbx + PyTextIOWrapperObject.t_snapshot_b], rax
    mov rax, [rbp - TSK_LIMBS + 8]
    mov [rbx + PyTextIOWrapperObject.t_snapshot_flg], rax
    or dword [rbx + PyTextIOWrapperObject.t_flags], TW_HAS_SNAPSHOT

    mov rcx, [rbp - TSK_LIMBS + 24] ; chars_to_skip
    cmp [r12 + PyStrObject.ob_length], rcx
    jl .tsk_cant_restore
    mov [rbx + PyTextIOWrapperObject.t_dec_pos], rcx
    ; Sync t_dec_bpos for rcx codepoints
    mov rax, [r12 + PyStrObject.ob_size]
    cmp rax, [r12 + PyStrObject.ob_length]
    je .tsk_skip_ascii
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, rax
    xor edx, edx
    extern tw_utf8_advance_cp
    call tw_utf8_advance_cp
    mov [rbx + PyTextIOWrapperObject.t_dec_bpos], rax
    jmp .tsk_after_dec
.tsk_skip_ascii:
    mov [rbx + PyTextIOWrapperObject.t_dec_bpos], rcx

.tsk_after_dec:
    ; Reset encoder state based on cookie != 0
    mov rax, [rbp - TSK_LIMBS]
    or rax, [rbp - TSK_LIMBS + 8]
    or rax, [rbp - TSK_LIMBS + 16]
    or rax, [rbp - TSK_LIMBS + 24]
    or rax, [rbp - TSK_LIMBS + 32]
    xor esi, esi
    test rax, rax
    setnz sil
    mov rdi, rbx
    call tw_reset_encoder_pos
    ERR_M1 .tsk_fail_own

    mov rax, [rbp - TSK_COOKIE]
    cmp qword [rbp - TSK_OWN], 0
    jne .tsk_ret_rax
    INCREF_V rax, rcx
.tsk_ret_rax:
    pop r12
    pop rbx
    leave
    ret

.tsk_drop_chunk:
    mov rdi, [rbp - TSK_CHUNK]
    DECREF_V rdi, rcx
    jmp .tsk_fail_own
.tsk_cant_restore:
    lea rdi, [rel exc_OSError_type]
    lea rsi, [rel tw_msg_cant_restore]
    call set_exception
    jmp .tsk_fail_own
.tsk_neg_seek:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel tw_msg_neg_seek]
    call set_exception
    jmp .tsk_fail_own
.tsk_nonzero_cur:
    mov rdi, [rel io_unsupported_type]
    lea rsi, [rel tw_msg_nonzero_cur]
    call set_exception
    jmp .tsk_fail
.tsk_nonzero_end:
    mov rdi, [rel io_unsupported_type]
    lea rsi, [rel tw_msg_nonzero_end]
    call set_exception
    jmp .tsk_fail
.tsk_bad_whence:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel tw_msg_bad_whence]
    call set_exception
    jmp .tsk_fail
.tsk_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel tw_msg_closed_tell]
    call set_exception
    jmp .tsk_fail
.tsk_not_seekable:
    mov rdi, [rel io_unsupported_type]
    lea rsi, [rel tw_msg_not_seekable]
    call set_exception
    jmp .tsk_fail
.tsk_arity:
    SET_EXC exc_TypeError_type, "seek() takes 1 or 2 arguments"
    jmp .tsk_fail
.tsk_fail_own:
    cmp qword [rbp - TSK_OWN], 0
    je .tsk_fail
    mov rdi, [rbp - TSK_COOKIE]
    DECREF_V rdi, rcx
.tsk_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC tw_seek_fn

;; ============================================================================
;; TextIOWrapper.flush(self) -> None or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_flush_fn, 8   ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "flush() takes no keyword arguments", .twfl_fail
    cmp rsi, 1
    jne .twfl_arity
    mov rbx, [rdi + ARG0]
    mov rdi, rbx
    call tw_check_detached
    ERR_NULL .twfl_fail
    mov rdi, rbx
    call tw_buffer_is_closed
    ERR_M1 .twfl_fail
    test eax, eax
    jnz .twfl_closed
    mov rdi, rbx
    call tw_writeflush
    ERR_M1 .twfl_fail
    mov rdi, rbx
    call tw_is_fast_buf
    test eax, eax
    jz .twfl_slow
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    call buf_flush_native
    ERR_M1 .twfl_fail
    jmp .twfl_done
.twfl_slow:
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    lea rsi, [rel im_n_flush]
    call buf_call_method_0
    ERR_NULL .twfl_fail
    DECREF_V rax, rcx
.twfl_done:
    and dword [rbx + PyTextIOWrapperObject.t_flags], ~TW_TELLING
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_SEEKABLE
    jz .twfl_ret
    or dword [rbx + PyTextIOWrapperObject.t_flags], TW_TELLING
.twfl_ret:
    RET_NONE
    pop rbx
    leave
    ret
.twfl_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel tw_msg_closed_op]
    call set_exception
    jmp .twfl_fail
.twfl_arity:
    SET_EXC exc_TypeError_type, "flush() takes no arguments"
.twfl_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_flush_fn

;; ============================================================================
;; TextIOWrapper._dealloc_warn(self, source) -> None
;; ============================================================================
TDW_SRC   equ 8
TDW_NAME  equ 16
TDW_METH  equ 24
TDW_ARGS  equ 40
TDW_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL tw_dealloc_warn_fn, TDW_FRAME
    push rbx
    cmp rsi, 2
    jl .tdw_done
    mov rbx, [rdi + ARG0]
    mov rax, [rdi + ARG1]
    mov [rbp - TDW_SRC], rax
    cmp qword [rbx + PyTextIOWrapperObject.t_buffer], 0
    je .tdw_done
    lea rdi, [rel tw_n_dealloc_warn]
    call str_from_cstr_heap
    mov [rbp - TDW_NAME], rax
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared below
    mov [rbp - TDW_METH], rax
    mov rdi, [rbp - TDW_NAME]
    call obj_decref
    mov rbx, [rbp - TDW_METH]
    test rbx, rbx
    jz .tdw_clr
    mov rax, [rbp - TDW_SRC]
    mov [rbp - TDW_ARGS], rax
    mov rdi, rbx
    lea rsi, [rbp - TDW_ARGS]
    mov edx, 1
    extern obj_call_n
    call obj_call_n             ; err: ignored
    push rax
    sub rsp, 8
    mov rdi, rbx
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .tdw_clr
    DECREF_V rax, rcx
.tdw_clr:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .tdw_done
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.tdw_done:
    RET_NONE
    pop rbx
    leave
    ret
END_FUNC tw_dealloc_warn_fn

;; ============================================================================
;; TextIOWrapper.close(self) -> None or 0
;; Fails: 0
;; ============================================================================
TWCL_EXC  equ 8
TWCL_NAME equ 16
TWCL_FRAME equ 24               ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL tw_close_fn, TWCL_FRAME
    push rbx
    NO_KEYWORDS_RET "close() takes no keyword arguments", .twcl_fail
    cmp rsi, 1
    jne .twcl_arity
    mov rbx, [rdi + ARG0]
    mov rdi, rbx
    call tw_check_init
    ERR_M1 .twcl_fail
    cmp qword [rbx + PyTextIOWrapperObject.t_buffer], 0
    je .twcl_none
    mov rdi, rbx
    call tw_buffer_is_closed
    ERR_M1 .twcl_fail
    test eax, eax
    jnz .twcl_none

    ; Check _finalizing
    lea rdi, [rel tw_a_finalizing]
    call str_from_cstr_heap
    mov [rbp - TWCL_NAME], rax
    mov rdi, rbx
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared if absent
    push rax
    sub rsp, 8
    mov rdi, [rbp - TWCL_NAME]
    call obj_decref
    add rsp, 8
    pop rdi
    test rdi, rdi
    jz .twcl_clr_fin
    push rdi
    sub rsp, 8
    call obj_is_true            ; err: ignored
    mov rdx, rax
    add rsp, 8
    pop rdi
    push rdx
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rdx
    cmp rdx, 1
    jne .twcl_flush
    mov rdi, rbx
    lea rsi, [rel tw_n_dealloc_warn]
    mov rdx, rbx
    call buf_call_method_1      ; err: ignored
    ERR_NULL .twcl_clr_fin
    DECREF_V rax, rcx
    jmp .twcl_flush
.twcl_clr_fin:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .twcl_flush
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref

.twcl_flush:
    mov qword [rbp - TWCL_EXC], 0
    mov rdi, rbx
    lea rsi, [rel im_n_flush]
    call buf_call_method_0      ; err: saved in TWCL_EXC across buffer.close()
    test rax, rax
    jnz .twcl_flush_ok
    call exc_fetch
    mov [rbp - TWCL_EXC], rax
    jmp .twcl_close_buf
.twcl_flush_ok:
    DECREF_V rax, rcx

.twcl_close_buf:
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    test rdi, rdi
    jz .twcl_finish_exc
    lea rsi, [rel im_n_close]
    call buf_call_method_0      ; err: chains TWCL_EXC as __context__ if raises
    ERR_NULL .twcl_buf_raised
    DECREF_V rax, rcx
.twcl_finish_exc:
    mov rdi, [rbp - TWCL_EXC]
    test rdi, rdi
    jz .twcl_none
    call exc_restore
    jmp .twcl_fail
.twcl_buf_raised:
    mov rsi, [rbp - TWCL_EXC]
    test rsi, rsi
    jz .twcl_fail
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .twcl_drop_old
    call exc_set_context
.twcl_drop_old:
    mov rdi, [rbp - TWCL_EXC]
    call obj_decref
    jmp .twcl_fail
.twcl_none:
    RET_NONE
    pop rbx
    leave
    ret
.twcl_arity:
    SET_EXC exc_TypeError_type, "close() takes no arguments"
.twcl_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_close_fn

;; ============================================================================
;; TextIOWrapper.detach(self) -> buffer or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_detach_fn, 8  ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "detach() takes no keyword arguments", .twdt_fail
    cmp rsi, 1
    jne .twdt_arity
    mov rbx, [rdi + ARG0]
    mov rdi, rbx
    call tw_check_detached
    ERR_NULL .twdt_fail
    mov rdi, rbx
    lea rsi, [rel im_n_flush]
    call buf_call_method_0
    ERR_NULL .twdt_fail
    DECREF_V rax, rcx
    mov rax, [rbx + PyTextIOWrapperObject.t_buffer]
    test rax, rax
    jz .twdt_detached
    mov qword [rbx + PyTextIOWrapperObject.t_buffer], 0
    and dword [rbx + PyTextIOWrapperObject.t_flags], ~TW_FAST_BUF
    pop rbx
    leave
    ret
.twdt_detached:
    mov rdi, rbx
    call tw_check_detached      ; err: sets ValueError
    jmp .twdt_fail
.twdt_arity:
    SET_EXC exc_TypeError_type, "detach() takes no arguments"
.twdt_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_detach_fn

;; ============================================================================
;; TextIOWrapper.truncate(self, pos=None) -> int or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_truncate_fn, 16 ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    NO_KEYWORDS_RET "truncate() takes no keyword arguments", .twtr_fail
    cmp rsi, 1
    jl .twtr_arity
    cmp rsi, 2
    jg .twtr_arity
    mov rbx, [rdi + ARG0]
    LOAD_NONE r12
    cmp rsi, 2
    jne .twtr_go
    mov r12, [rdi + ARG1]
.twtr_go:
    mov rdi, rbx
    call tw_check_detached
    ERR_NULL .twtr_fail
    mov rdi, rbx
    lea rsi, [rel im_n_flush]
    call buf_call_method_0
    ERR_NULL .twtr_fail
    DECREF_V rax, rcx
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    lea rsi, [rel im_n_truncate]
    mov rdx, r12
    call buf_call_method_1
    ERR_NULL .twtr_fail
    pop r12
    pop rbx
    leave
    ret
.twtr_arity:
    SET_EXC exc_TypeError_type, "truncate() takes at most 1 argument"
.twtr_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC tw_truncate_fn

;; ============================================================================
;; Forwarding methods: seekable, readable, writable, fileno, isatty
;; ============================================================================
;; tw_seekable_fn(rdi = args, rsi = nargs) -> rax = bool or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_seekable_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "seekable() takes no keyword arguments", .twsk_fail
    cmp rsi, 1
    jne .twsk_arity
    mov rbx, [rdi + ARG0]
    mov rdi, rbx
    call tw_check_detached
    ERR_NULL .twsk_fail
    mov rdi, rbx
    call tw_buffer_is_closed
    ERR_M1 .twsk_fail
    test eax, eax
    jnz .twsk_closed
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_SEEKABLE
    jnz .twsk_true
    RET_FALSE
    pop rbx
    leave
    ret
.twsk_true:
    RET_TRUE
    pop rbx
    leave
    ret
.twsk_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel tw_msg_closed_op]
    call set_exception
    jmp .twsk_fail
.twsk_arity:
    SET_EXC exc_TypeError_type, "seekable() takes no arguments"
.twsk_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_seekable_fn

;; ============================================================================
;; tw_readable_fn(rdi = args, rsi = nargs) -> rax = bool or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_readable_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "readable() takes no keyword arguments", .twr_fail
    cmp rsi, 1
    jne .twr_arity
    mov rdi, [rdi + ARG0]
    call tw_check_detached
    ERR_NULL .twr_fail
    mov rdi, rax
    lea rsi, [rel im_n_readable]
    call buf_call_method_0
    ERR_NULL .twr_fail
    pop rbx
    leave
    ret
.twr_arity:
    SET_EXC exc_TypeError_type, "readable() takes no arguments"
.twr_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_readable_fn

;; ============================================================================
;; tw_writable_fn(rdi = args, rsi = nargs) -> rax = bool or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_writable_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "writable() takes no keyword arguments", .tww_fail
    cmp rsi, 1
    jne .tww_arity
    mov rdi, [rdi + ARG0]
    call tw_check_detached
    ERR_NULL .tww_fail
    mov rdi, rax
    lea rsi, [rel im_n_writable]
    call buf_call_method_0
    ERR_NULL .tww_fail
    pop rbx
    leave
    ret
.tww_arity:
    SET_EXC exc_TypeError_type, "writable() takes no arguments"
.tww_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_writable_fn

;; ============================================================================
;; tw_fileno_fn(rdi = args, rsi = nargs) -> rax = int or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_fileno_fn, 8  ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "fileno() takes no keyword arguments", .twfn_fail
    cmp rsi, 1
    jne .twfn_arity
    mov rdi, [rdi + ARG0]
    call tw_check_detached
    ERR_NULL .twfn_fail
    mov rdi, rax
    lea rsi, [rel tw_n_fileno]
    call buf_call_method_0
    ERR_NULL .twfn_fail
    pop rbx
    leave
    ret
.twfn_arity:
    SET_EXC exc_TypeError_type, "fileno() takes no arguments"
.twfn_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_fileno_fn

;; ============================================================================
;; tw_isatty_fn(rdi = args, rsi = nargs) -> rax = bool or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_isatty_fn, 8  ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "isatty() takes no keyword arguments", .twit_fail
    cmp rsi, 1
    jne .twit_arity
    mov rdi, [rdi + ARG0]
    call tw_check_detached
    ERR_NULL .twit_fail
    mov rdi, rax
    lea rsi, [rel tw_n_isatty]
    call buf_call_method_0
    ERR_NULL .twit_fail
    pop rbx
    leave
    ret
.twit_arity:
    SET_EXC exc_TypeError_type, "isatty() takes no arguments"
.twit_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_isatty_fn

;; ============================================================================
;; Properties: encoding, errors, line_buffering, write_through, buffer,
;;             newlines, closed, name, _CHUNK_SIZE (rw)
;; ============================================================================
;; tw_encoding_get_fn(rdi = args, rsi = nargs) -> rax = str or None
;; ============================================================================
DEF_FUNC_LOCAL tw_encoding_get_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi + ARG0]
    mov rax, [rbx + PyTextIOWrapperObject.t_encoding]
    test rax, rax
    jz .teg_none
    INCREF rax
    pop rbx
    leave
    ret
.teg_none:
    RET_NONE
    pop rbx
    leave
    ret
END_FUNC tw_encoding_get_fn

;; ============================================================================
;; tw_errors_get_fn(rdi = args, rsi = nargs) -> rax = str or None
;; ============================================================================
DEF_FUNC_LOCAL tw_errors_get_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi + ARG0]
    mov rax, [rbx + PyTextIOWrapperObject.t_errors]
    test rax, rax
    jz .ter_none
    INCREF rax
    pop rbx
    leave
    ret
.ter_none:
    RET_NONE
    pop rbx
    leave
    ret
END_FUNC tw_errors_get_fn

;; ============================================================================
;; tw_line_buffering_get_fn(rdi = args, rsi = nargs) -> rax = bool
;; ============================================================================
DEF_FUNC_LOCAL tw_line_buffering_get_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi + ARG0]
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_LINE_BUF
    jnz .tlb_true
    RET_FALSE
    pop rbx
    leave
    ret
.tlb_true:
    RET_TRUE
    pop rbx
    leave
    ret
END_FUNC tw_line_buffering_get_fn

;; ============================================================================
;; tw_write_through_get_fn(rdi = args, rsi = nargs) -> rax = bool
;; ============================================================================
DEF_FUNC_LOCAL tw_write_through_get_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi + ARG0]
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_WRITE_THROUGH
    jnz .twt_true
    RET_FALSE
    pop rbx
    leave
    ret
.twt_true:
    RET_TRUE
    pop rbx
    leave
    ret
END_FUNC tw_write_through_get_fn

;; ============================================================================
;; tw_buffer_get_fn(rdi = args, rsi = nargs) -> rax = buffer or None
;; ============================================================================
DEF_FUNC_LOCAL tw_buffer_get_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi + ARG0]
    mov rax, [rbx + PyTextIOWrapperObject.t_buffer]
    test rax, rax
    jz .tbg_none
    INCREF_V rax, rcx
    pop rbx
    leave
    ret
.tbg_none:
    RET_NONE
    pop rbx
    leave
    ret
END_FUNC tw_buffer_get_fn

;; ============================================================================
;; tw_newlines_get_fn(rdi = args, rsi = nargs) -> rax = None / str / tuple or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_newlines_get_fn, 16 ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    mov rbx, [rdi + ARG0]
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    test rdi, rdi
    jnz .tng_from_dec
    ; Inline fast decoder: return newlines from t_seennl when universal
    cmp dword [rbx + PyTextIOWrapperObject.t_nl_mode], TW_NL_EMPTY
    ja .tng_none
    mov edi, [rbx + PyTextIOWrapperObject.t_seennl]
    call tw_newlines_from_mask
    pop r12
    pop rbx
    leave
    ret
.tng_from_dec:
    lea rdi, [rel tw_a_newlines]
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    mov rsi, r12
    call obj_getattr_opt        ; err: if absent return None
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    test rbx, rbx
    jz .tng_chk_exc
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.tng_chk_exc:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .tng_fail
.tng_none:
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.tng_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC tw_newlines_get_fn

;; ============================================================================
;; tw_closed_get_fn(rdi = args, rsi = nargs) -> rax = bool or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_closed_get_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi + ARG0]
    mov rdi, rbx
    call tw_check_detached
    ERR_NULL .tcg_fail
    mov rdi, rbx
    call tw_buffer_is_closed
    ERR_M1 .tcg_fail
    test eax, eax
    jnz .tcg_true
    RET_FALSE
    pop rbx
    leave
    ret
.tcg_true:
    RET_TRUE
    pop rbx
    leave
    ret
.tcg_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_closed_get_fn

;; ============================================================================
;; tw_name_get_fn(rdi = args, rsi = nargs) -> rax = Value or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_name_get_fn, 16 ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    mov rdi, [rdi + ARG0]
    call tw_check_detached
    ERR_NULL .tng_fail
    mov rbx, rax
    lea rdi, [rel tw_a_name]
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rbx
    mov rsi, r12
    call obj_getattr_raw        ; err: 0 handled below
    test rax, rax
    jnz .tng_ok
    cmp qword [gs:ThreadState.current_exception], 0
    jne .tng_drop_fail
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call set_no_attribute
.tng_drop_fail:
    mov rdi, r12
    call obj_decref
    jmp .tng_fail
.tng_ok:
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.tng_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC tw_name_get_fn

;; ============================================================================
;; tw_chunk_size_get_fn / tw_chunk_size_set_fn (_CHUNK_SIZE rw property)
;; ============================================================================
;; tw_chunk_size_get_fn(rdi = args, rsi = nargs) -> rax = int
;; ============================================================================
DEF_FUNC_LOCAL tw_chunk_size_get_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi + ARG0]
    mov rax, [rbx + PyTextIOWrapperObject.t_chunk_size]
    V_PACK_I64 rax, rcx
    pop rbx
    leave
    ret
END_FUNC tw_chunk_size_get_fn

;; ============================================================================
;; tw_chunk_size_set_fn(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_chunk_size_set_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    cmp rsi, 2
    jne .tcs_fail
    mov rbx, [rdi + ARG0]
    mov rdi, [rdi + ARG1]
    call obj_as_index
    ERR_M1 .tcs_fail
    test rax, rax
    jle .tcs_bad
    mov [rbx + PyTextIOWrapperObject.t_chunk_size], rax
    RET_NONE
    pop rbx
    leave
    ret
.tcs_bad:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel tw_msg_bad_chunk]
    call set_exception
.tcs_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_chunk_size_set_fn

;; ============================================================================
;; tw_getstate_fn(rdi = args, rsi = nargs) -> TypeError
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tw_getstate_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel tw_msg_no_pickle]
    call set_exception
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_getstate_fn

;; ============================================================================
;; tw_repr_append(rdi = acc str owned, rsi = cstr to append) -> rax = new str or 0
;; Fails: 0
;; Consumes rdi (always decrefs it).
;; ============================================================================
TRA_ACC   equ 8
TRA_ADD   equ 16
TRA_FRAME equ 16                ; + 1 push = 24? Use 24!
TRA_FRAME_A equ 24              ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL tw_repr_append_cstr, TRA_FRAME_A
    push rbx
    mov [rbp - TRA_ACC], rdi
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - TRA_ADD], rax
    mov rdi, [rbp - TRA_ACC]
    mov rsi, rax
    call str_concat             ; err: returned after decrefs
    mov rbx, rax
    mov rdi, [rbp - TRA_ACC]
    call obj_decref
    mov rdi, [rbp - TRA_ADD]
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC tw_repr_append_cstr

;; ============================================================================
;; tw_repr_fn(rdi = args, rsi = nargs) -> rax = str or 0
;; Fails: 0
;; "<mod.qual[ name=...][ mode=...] encoding=...>"
;; ============================================================================
TRP_SELF  equ 8
TRP_ACC   equ 16
TRP_TMP   equ 24
TRP_VAL   equ 32
TRP_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL tw_repr_fn, TRP_FRAME
    push rbx
    NO_KEYWORDS_RET "__repr__() takes no keyword arguments", .trp_fail
    cmp rsi, 1
    jne .trp_arity
    mov rbx, [rdi + ARG0]
    mov rdi, rbx
    call tw_check_init
    ERR_M1 .trp_fail
    mov [rbp - TRP_SELF], rbx

    lea rdi, [rel tw_msg_repr_lt]
    call str_from_cstr_heap
    mov [rbp - TRP_ACC], rax

    ; __module__
    lea rdi, [rel tw_a_mod]
    call str_from_cstr_heap
    mov [rbp - TRP_TMP], rax
    mov rdi, [rbx + PyObject.ob_type]
    mov rsi, rax
    call obj_getattr_raw        ; err: checked after decref
    mov [rbp - TRP_VAL], rax
    mov rdi, [rbp - TRP_TMP]
    call obj_decref
    mov rsi, [rbp - TRP_VAL]
    test rsi, rsi
    jz .trp_drop_acc
    mov rdi, [rbp - TRP_ACC]
    call str_concat             ; err: checked after decrefs
    mov [rbp - TRP_TMP], rax
    mov rdi, [rbp - TRP_ACC]
    call obj_decref
    mov rdi, [rbp - TRP_VAL]
    DECREF_V rdi, rcx
    mov rax, [rbp - TRP_TMP]
    test rax, rax
    jz .trp_fail
    mov [rbp - TRP_ACC], rax

    mov rdi, rax
    lea rsi, [rel tw_msg_repr_dot]
    call tw_repr_append_cstr
    ERR_NULL .trp_fail
    mov [rbp - TRP_ACC], rax

    ; __qualname__
    lea rdi, [rel tw_a_qual]
    call str_from_cstr_heap
    mov [rbp - TRP_TMP], rax
    mov rdi, [rbx + PyObject.ob_type]
    mov rsi, rax
    call obj_getattr_raw        ; err: checked after decref
    mov [rbp - TRP_VAL], rax
    mov rdi, [rbp - TRP_TMP]
    call obj_decref
    mov rsi, [rbp - TRP_VAL]
    test rsi, rsi
    jz .trp_drop_acc
    mov rdi, [rbp - TRP_ACC]
    call str_concat             ; err: checked after decrefs
    mov [rbp - TRP_TMP], rax
    mov rdi, [rbp - TRP_ACC]
    call obj_decref
    mov rdi, [rbp - TRP_VAL]
    DECREF_V rdi, rcx
    mov rax, [rbp - TRP_TMP]
    test rax, rax
    jz .trp_fail
    mov [rbp - TRP_ACC], rax

    ; Optional name=repr(self.name)
    lea rdi, [rel tw_a_name]
    call str_from_cstr_heap
    mov [rbp - TRP_TMP], rax
    mov rdi, rbx
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared on failure
    mov [rbp - TRP_VAL], rax
    mov rdi, [rbp - TRP_TMP]
    call obj_decref
    mov rdi, [rbp - TRP_VAL]
    test rdi, rdi
    jz .trp_clr_name
    call obj_repr               ; err: cleared on failure
    mov [rbp - TRP_TMP], rax
    mov rdi, [rbp - TRP_VAL]
    DECREF_V rdi, rcx
    cmp qword [rbp - TRP_TMP], 0
    je .trp_clr_name
    mov rdi, [rbp - TRP_ACC]
    lea rsi, [rel tw_msg_repr_name]
    call tw_repr_append_cstr
    ERR_NULL .trp_drop_tmp
    mov [rbp - TRP_ACC], rax
    mov rdi, rax
    mov rsi, [rbp - TRP_TMP]
    call str_concat             ; err: checked after decrefs
    mov [rbp - TRP_VAL], rax
    mov rdi, [rbp - TRP_ACC]
    call obj_decref
    mov rdi, [rbp - TRP_TMP]
    call obj_decref
    mov rax, [rbp - TRP_VAL]
    test rax, rax
    jz .trp_fail
    mov [rbp - TRP_ACC], rax
    jmp .trp_try_mode
.trp_clr_name:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .trp_try_mode
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref

.trp_try_mode:
    ; Optional mode=repr(self.mode)
    lea rdi, [rel tw_a_mode]
    call str_from_cstr_heap
    mov [rbp - TRP_TMP], rax
    mov rdi, rbx
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared on failure
    mov [rbp - TRP_VAL], rax
    mov rdi, [rbp - TRP_TMP]
    call obj_decref
    mov rdi, [rbp - TRP_VAL]
    test rdi, rdi
    jz .trp_clr_mode
    call obj_repr               ; err: cleared on failure
    mov [rbp - TRP_TMP], rax
    mov rdi, [rbp - TRP_VAL]
    DECREF_V rdi, rcx
    cmp qword [rbp - TRP_TMP], 0
    je .trp_clr_mode
    mov rdi, [rbp - TRP_ACC]
    lea rsi, [rel tw_msg_repr_mode]
    call tw_repr_append_cstr
    ERR_NULL .trp_drop_tmp
    mov [rbp - TRP_ACC], rax
    mov rdi, rax
    mov rsi, [rbp - TRP_TMP]
    call str_concat             ; err: checked after decrefs
    mov [rbp - TRP_VAL], rax
    mov rdi, [rbp - TRP_ACC]
    call obj_decref
    mov rdi, [rbp - TRP_TMP]
    call obj_decref
    mov rax, [rbp - TRP_VAL]
    test rax, rax
    jz .trp_fail
    mov [rbp - TRP_ACC], rax
    jmp .trp_enc
.trp_clr_mode:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .trp_enc
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref

.trp_enc:
    ; encoding=repr(self.encoding)
    mov rdi, [rbp - TRP_ACC]
    lea rsi, [rel tw_msg_repr_enc]
    call tw_repr_append_cstr
    ERR_NULL .trp_fail
    mov [rbp - TRP_ACC], rax
    mov rdi, [rbx + PyTextIOWrapperObject.t_encoding]
    test rdi, rdi
    jnz .trp_enc_repr
    LOAD_NONE rdi
.trp_enc_repr:
    call obj_repr
    ERR_NULL .trp_drop_acc
    mov [rbp - TRP_TMP], rax
    mov rdi, [rbp - TRP_ACC]
    mov rsi, rax
    call str_concat             ; err: checked after decrefs
    mov [rbp - TRP_VAL], rax
    mov rdi, [rbp - TRP_ACC]
    call obj_decref
    mov rdi, [rbp - TRP_TMP]
    call obj_decref
    mov rax, [rbp - TRP_VAL]
    test rax, rax
    jz .trp_fail
    mov rdi, rax
    lea rsi, [rel tw_msg_repr_gt]
    call tw_repr_append_cstr
    ERR_NULL .trp_fail
    pop rbx
    leave
    ret

.trp_drop_tmp:
    mov rdi, [rbp - TRP_TMP]
    call obj_decref
    jmp .trp_fail
.trp_drop_acc:
    mov rdi, [rbp - TRP_ACC]
    call obj_decref
    jmp .trp_fail
.trp_arity:
    SET_EXC exc_TypeError_type, "__repr__() takes no arguments"
.trp_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_repr_fn

;; ============================================================================
;; GC / dealloc hooks for TextIOWrapper
;; ============================================================================
;; tw_traverse(rdi = self, r14 = visitproc) -> rax = 0
;; ============================================================================
DEF_FUNC_LOCAL tw_traverse, 8   ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyTextIOWrapperObject.inst_dict]
    call gc_visit_inst_dict
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyTextIOWrapperObject.t_encoding]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyTextIOWrapperObject.t_errors]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyTextIOWrapperObject.t_encoder]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyTextIOWrapperObject.t_dec_str]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyTextIOWrapperObject.t_snapshot_b]
    VISIT_V rdi, rax
    mov rax, [rbx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .twt_done
    VISIT_PTR rax
.twt_done:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC tw_traverse

;; ============================================================================
;; tw_clear(rdi = self) -> rax = 0
;; ============================================================================
DEF_FUNC_LOCAL tw_clear, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyTextIOWrapperObject.inst_dict]
    test rdi, rdi
    jz .twc_1
    mov qword [rbx + PyTextIOWrapperObject.inst_dict], 0
    call obj_decref
.twc_1:
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    test rdi, rdi
    jz .twc_2
    mov qword [rbx + PyTextIOWrapperObject.t_buffer], 0
    DECREF_V rdi, rcx
.twc_2:
    mov rdi, [rbx + PyTextIOWrapperObject.t_encoding]
    test rdi, rdi
    jz .twc_3
    mov qword [rbx + PyTextIOWrapperObject.t_encoding], 0
    call obj_decref
.twc_3:
    mov rdi, [rbx + PyTextIOWrapperObject.t_errors]
    test rdi, rdi
    jz .twc_4
    mov qword [rbx + PyTextIOWrapperObject.t_errors], 0
    call obj_decref
.twc_4:
    mov rdi, [rbx + PyTextIOWrapperObject.t_encoder]
    test rdi, rdi
    jz .twc_5
    mov qword [rbx + PyTextIOWrapperObject.t_encoder], 0
    DECREF_V rdi, rcx
.twc_5:
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    test rdi, rdi
    jz .twc_6
    mov qword [rbx + PyTextIOWrapperObject.t_decoder], 0
    DECREF_V rdi, rcx
.twc_6:
    mov rdi, [rbx + PyTextIOWrapperObject.t_dec_str]
    test rdi, rdi
    jz .twc_7
    mov qword [rbx + PyTextIOWrapperObject.t_dec_str], 0
    call obj_decref
.twc_7:
    mov rdi, [rbx + PyTextIOWrapperObject.t_snapshot_b]
    test rdi, rdi
    jz .twc_done
    mov qword [rbx + PyTextIOWrapperObject.t_snapshot_b], 0
    call obj_decref
.twc_done:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC tw_clear

;; ============================================================================
;; tw_dealloc(rdi = self) -> void
;; ============================================================================
DEF_FUNC_LOCAL tw_dealloc, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyTextIOWrapperObject.t_pending_buf]
    test rdi, rdi
    jz .twd_clear
    mov qword [rbx + PyTextIOWrapperObject.t_pending_buf], 0
    call ap_free
.twd_clear:
    ; Release all owned Python fields (except inst_dict, handled by base_dealloc)
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    test rdi, rdi
    jz .twd_2
    mov qword [rbx + PyTextIOWrapperObject.t_buffer], 0
    DECREF_V rdi, rcx
.twd_2:
    mov rdi, [rbx + PyTextIOWrapperObject.t_encoding]
    test rdi, rdi
    jz .twd_3
    mov qword [rbx + PyTextIOWrapperObject.t_encoding], 0
    call obj_decref
.twd_3:
    mov rdi, [rbx + PyTextIOWrapperObject.t_errors]
    test rdi, rdi
    jz .twd_4
    mov qword [rbx + PyTextIOWrapperObject.t_errors], 0
    call obj_decref
.twd_4:
    mov rdi, [rbx + PyTextIOWrapperObject.t_encoder]
    test rdi, rdi
    jz .twd_5
    mov qword [rbx + PyTextIOWrapperObject.t_encoder], 0
    DECREF_V rdi, rcx
.twd_5:
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    test rdi, rdi
    jz .twd_6
    mov qword [rbx + PyTextIOWrapperObject.t_decoder], 0
    DECREF_V rdi, rcx
.twd_6:
    mov rdi, [rbx + PyTextIOWrapperObject.t_dec_str]
    test rdi, rdi
    jz .twd_7
    mov qword [rbx + PyTextIOWrapperObject.t_dec_str], 0
    call obj_decref
.twd_7:
    mov rdi, [rbx + PyTextIOWrapperObject.t_snapshot_b]
    test rdi, rdi
    jz .twd_zero
    mov qword [rbx + PyTextIOWrapperObject.t_snapshot_b], 0
    call obj_decref
.twd_zero:
    mov qword [rbx + PyTextIOWrapperObject.t_dec_pos], 0
    mov qword [rbx + PyTextIOWrapperObject.t_dec_bpos], 0
    mov qword [rbx + PyTextIOWrapperObject.t_snapshot_flg], 0
    mov qword [rbx + PyTextIOWrapperObject.t_pending_len], 0
    mov qword [rbx + PyTextIOWrapperObject.t_pending_cap], 0
    mov qword [rbx + PyTextIOWrapperObject.t_chunk_size], 0
    mov qword [rbx + PyTextIOWrapperObject.t_buf_dict_ver], 0
    mov dword [rbx + PyTextIOWrapperObject.t_flags], 0
    mov dword [rbx + PyTextIOWrapperObject.t_nl_mode], 0
    mov dword [rbx + PyTextIOWrapperObject.t_fast_enc], 0
    mov dword [rbx + PyTextIOWrapperObject.t_seennl], 0
    mov dword [rbx + PyTextIOWrapperObject.t_utf8_carry], 0
    mov dword [rbx + PyTextIOWrapperObject.t_utf8_clen], 0
    mov qword [rbx + PyTextIOWrapperObject.t_write_ver], 0
    mov rdi, rbx
    pop rbx
    leave
    jmp [rel tw_base_dealloc]
END_FUNC tw_dealloc

;; ============================================================================
;; tw_add_rw_property(rdi = ns, rsi = name cstr, rdx = fget, rcx = fset) -> void
;; ============================================================================
TRWP_NS   equ 8
TRWP_NAME equ 16
TRWP_FGET equ 24
TRWP_FSET equ 32
TRWP_PROP equ 40
TRWP_KEY  equ 48
TRWP_ARGS equ 64                ; 2-slot argv at -64..-48
TRWP_FRAME equ 64               ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL tw_add_rw_property, TRWP_FRAME
    mov [rbp - TRWP_NS], rdi
    mov [rbp - TRWP_NAME], rsi
    mov [rbp - TRWP_FSET], rcx
    mov rdi, rdx
    call builtin_func_new
    mov [rbp - TRWP_FGET], rax
    mov [rbp - TRWP_ARGS], rax
    mov rdi, [rbp - TRWP_FSET]
    mov rsi, [rbp - TRWP_NAME]
    call builtin_func_new
    mov [rbp - TRWP_FSET], rax
    mov [rbp - TRWP_ARGS + 8], rax
    lea rdi, [rel property_type]
    lea rsi, [rbp - TRWP_ARGS]
    mov edx, 2
    call property_construct     ; err: 2 positional args never fails
    mov [rbp - TRWP_PROP], rax
    mov rdi, [rbp - TRWP_FGET]
    call obj_decref
    mov rdi, [rbp - TRWP_FSET]
    call obj_decref
    mov rdi, [rbp - TRWP_NAME]
    call str_from_cstr_heap
    mov [rbp - TRWP_KEY], rax
    mov rdi, [rbp - TRWP_NS]
    mov rsi, rax
    mov rdx, [rbp - TRWP_PROP]
    call dict_set_str
    mov rdi, [rbp - TRWP_PROP]
    call obj_decref
    mov rdi, [rbp - TRWP_KEY]
    call obj_decref
    leave
    ret
END_FUNC tw_add_rw_property

;; ============================================================================
;; io_make_text_types(rdi = _TextIOBase, rsi = mod_dict) -> void
;; Builds IncrementalNewlineDecoder and TextIOWrapper and installs them in
;; mod_dict.
;; ============================================================================
MTT_BASE  equ 8
MTT_DICT  equ 16
MTT_BASES equ 24
MTT_NS    equ 32
MTT_NAME  equ 40
MTT_MOD   equ 48
MTT_ATTR  equ 56
MTT_TYPE  equ 64
MTT_FRAME equ 72                ; + 1 push = 80, 16-aligned
DEF_FUNC io_make_text_types, MTT_FRAME
    push rbx
    mov [rbp - MTT_BASE], rdi
    mov [rbp - MTT_DICT], rsi

    ; 1. Build and register IncrementalNewlineDecoder
    call io_make_nldecoder
    mov [rbp - MTT_TYPE], rax
    lea rdi, [rel im_n_NLDecoder_reg]
    call str_from_cstr_heap
    mov [rbp - MTT_NAME], rax
    mov rdi, [rbp - MTT_DICT]
    mov rsi, rax
    mov rdx, [rbp - MTT_TYPE]
    call dict_set               ; err: str key into fresh module dict cannot fail
    mov rdi, [rbp - MTT_TYPE]
    call obj_decref
    mov rdi, [rbp - MTT_NAME]
    call obj_decref

    ; 2. Build TextIOWrapper over _TextIOBase
    mov rdi, [rbp - MTT_BASE]
    call io_bases1
    mov [rbp - MTT_BASES], rax

    call dict_new
    mov rbx, rax
    mov [rbp - MTT_NS], rax

    mov rdi, rbx
    lea rsi, [rel tw_new_fn]
    call add_new_staticmethod
    IO_METHOD_KW im_n_init,        tw_init_fn
    IO_METHOD_KW tw_n_reconfigure, tw_reconfigure_fn
    IO_METHOD im_n_write,          tw_write_fn
    IO_METHOD im_n_read,           tw_read_fn
    IO_METHOD tw_n_readline,       tw_readline_fn
    IO_METHOD tw_n_iter,           tw_iter_fn
    IO_METHOD tw_n_next,           tw_next_fn
    IO_METHOD im_n_tell,           tw_tell_fn
    IO_METHOD im_n_seek,           tw_seek_fn
    IO_METHOD im_n_flush,          tw_flush_fn
    IO_METHOD im_n_close,          tw_close_fn
    IO_METHOD tw_n_detach,         tw_detach_fn
    IO_METHOD im_n_truncate,       tw_truncate_fn
    IO_METHOD im_n_seekable,       tw_seekable_fn
    IO_METHOD im_n_readable,       tw_readable_fn
    IO_METHOD im_n_writable,       tw_writable_fn
    IO_METHOD tw_n_fileno,         tw_fileno_fn
    IO_METHOD tw_n_isatty,         tw_isatty_fn
    IO_METHOD tw_n_dealloc_warn,   tw_dealloc_warn_fn
    IO_METHOD tw_n_repr,           tw_repr_fn
    IO_METHOD tw_n_getstate,       tw_getstate_fn

    IO_PROPERTY tw_a_encoding,       tw_encoding_get_fn
    IO_PROPERTY tw_a_errors,         tw_errors_get_fn
    IO_PROPERTY tw_a_line_buffering, tw_line_buffering_get_fn
    IO_PROPERTY tw_a_write_through,  tw_write_through_get_fn
    IO_PROPERTY tw_a_buffer,         tw_buffer_get_fn
    IO_PROPERTY tw_a_newlines,       tw_newlines_get_fn
    IO_PROPERTY im_a_closed,         tw_closed_get_fn
    IO_PROPERTY tw_a_name,           tw_name_get_fn

    mov rdi, rbx
    lea rsi, [rel tw_a_chunk_size]
    lea rdx, [rel tw_chunk_size_get_fn]
    lea rcx, [rel tw_chunk_size_set_fn]
    call tw_add_rw_property

    lea rdi, [rel im_n_module]
    call str_from_cstr_heap
    mov [rbp - MTT_MOD], rax
    lea rdi, [rel im_modattr]
    call str_from_cstr_heap
    mov [rbp - MTT_ATTR], rax
    mov rdi, rbx
    mov rsi, [rbp - MTT_MOD]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - MTT_ATTR]
    call obj_decref
    mov rdi, [rbp - MTT_MOD]
    call obj_decref

    lea rdi, [rel tw_a_doc]
    call str_from_cstr_heap
    mov [rbp - MTT_MOD], rax
    lea rdi, [rel tw_doc_str]
    call str_from_cstr_heap
    mov [rbp - MTT_ATTR], rax
    mov rdi, rbx
    mov rsi, [rbp - MTT_MOD]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - MTT_ATTR]
    call obj_decref
    mov rdi, [rbp - MTT_MOD]
    call obj_decref

    extern dict_add_getset
    mov rdi, rbx
    CSTRING rsi, "_finalizing"
    lea rdx, [rel tw_get_finalizing]
    lea rcx, [rel tw_set_finalizing]
    call dict_add_getset

    lea rdi, [rel im_n_TextIOWrapper]
    call str_from_cstr_heap
    mov [rbp - MTT_NAME], rax
    mov rdi, rax
    mov rsi, [rbp - MTT_BASES]
    mov rdx, [rbp - MTT_NS]
    call type_from_parts
    mov rbx, rax
    mov rdi, rbx
    call type_stamp_methods
    mov rdi, [rbp - MTT_NAME]
    call obj_decref
    mov rdi, [rbp - MTT_BASES]
    call obj_decref

    mov qword [rbx + PyTypeObject.tp_basicsize], PyTextIOWrapperObject_size
    mov [rel io_textiowrapper_type], rbx
    mov rax, [rbx + PyTypeObject.tp_dealloc]
    mov [rel tw_base_dealloc], rax
    lea rax, [rel tw_dealloc]
    mov [rbx + PyTypeObject.tp_dealloc], rax
    lea rax, [rel tw_traverse]
    mov [rbx + PyTypeObject.tp_traverse], rax
    lea rax, [rel tw_clear]
    mov [rbx + PyTypeObject.tp_clear], rax
    lea rax, [rel tw_tp_iter]
    mov [rbx + PyTypeObject.tp_iter], rax
    lea rax, [rel tw_tp_iternext]
    mov [rbx + PyTypeObject.tp_iternext], rax

    mov [rbp - MTT_TYPE], rbx
    lea rdi, [rel im_n_TextIOWrapper]
    call str_from_cstr_heap
    mov [rbp - MTT_NAME], rax
    mov rdi, [rbp - MTT_DICT]
    mov rsi, rax
    mov rdx, [rbp - MTT_TYPE]
    call dict_set               ; err: str key into fresh module dict cannot fail
    mov rdi, [rbp - MTT_TYPE]
    call obj_decref
    mov rdi, [rbp - MTT_NAME]
    call obj_decref

    pop rbx
    leave
    ret
END_FUNC io_make_text_types

;; tw_get_finalizing(rdi = PyTextIOWrapperObject*) -> rax = bool
DEF_FUNC_LOCAL tw_get_finalizing
    lea rax, [rel bool_true]
    test dword [rdi + PyTextIOWrapperObject.t_flags], TW_FINALIZING
    jnz .ret_bool
    lea rax, [rel bool_false]
.ret_bool:
    INCREF rax
    leave
    ret
END_FUNC tw_get_finalizing

;; tw_set_finalizing(rdi = PyTextIOWrapperObject*, rsi = val or 0) -> rax = 0 or -1
;; Fails: -1
DEF_FUNC_LOCAL tw_set_finalizing
    test rsi, rsi
    jz .no_del
    CMP_SYM rsi, bool_true
    je .set_true
    CMP_SYM rsi, bool_false
    je .set_false
    SET_EXC exc_TypeError_type, "attribute value type must be bool"
    mov rax, -1
    leave
    ret
.set_true:
    or dword [rdi + PyTextIOWrapperObject.t_flags], TW_FINALIZING
    xor eax, eax
    leave
    ret
.set_false:
    and dword [rdi + PyTextIOWrapperObject.t_flags], ~TW_FINALIZING
    xor eax, eax
    leave
    ret
.no_del:
    extern exc_AttributeError_type
    SET_EXC exc_AttributeError_type, "cannot delete attribute"
    mov rax, -1
    leave
    ret
END_FUNC tw_set_finalizing
