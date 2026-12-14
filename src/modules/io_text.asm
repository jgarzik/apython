; io_text.asm - Core engine for _io.TextIOWrapper
;
; Owns buffer bridge helpers, pending write buffer flushing, streaming chunk
; reads with inline UTF-8/ASCII/Latin-1 fast path and snapshot support,
; readline / read / write cores, and lazy encoder/decoder materialization.
; Type construction, Python methods, tell/seek cookies, and reconfigure live
; in io_text_types.asm.

%include "macros.inc"
%include "object.inc"
%include "sync.inc"
%include "io.inc"

; --- from io.asm / io_buffered.asm / io_buffered_types.asm / io_text_codec.asm ---
extern io_unsupported_type
extern io_bufferedreader_type
extern io_bufferedwriter_type
extern io_bufferedrandom_type
extern io_nldecoder_type
extern buf_read1_into_buf
extern buf_write_raw_bytes
extern buf_flush_native
extern buf_raw_is_closed
extern buf_call_method_0
extern buf_call_method_1
extern buf_call_method_2
extern tw_fast_decode_bytes
extern tw_scan_byte
extern tw_utf8_count_cp
extern tw_utf8_advance_cp
extern im_n_read
extern im_n_write
extern im_n_flush
extern im_a_closed

; --- runtime / objects ---
extern ap_malloc
extern ap_realloc
extern ap_free
extern ap_memcpy
extern dict_get
extern obj_decref
extern obj_is_true
extern obj_call_n
extern obj_getattr_raw
extern import_module
extern str_alloc_bytes
extern str_from_cstr_heap
extern str_intern_cstr
extern str_method_encode
extern str_type
extern bytes_from_data
extern bytes_new
extern bytes_type
extern tuple_new
extern bool_true
extern bool_false
extern exc_ValueError_type
extern exc_TypeError_type
extern exc_OSError_type
extern set_exception
extern type_is_subtype
extern PyObject_GetBuffer
extern PyBuffer_Release

; --- exports to io_text_types.asm (and Phase 4 builtin_print) ---
global tw_check_init
global tw_check_detached
global tw_check_buf_fast
global tw_is_fast_buf
global tw_buffer_is_closed
global tw_reset_decoded
global tw_reset_snapshot
global tw_writeflush
global tw_get_encoder
global tw_materialize_decoder
global tw_readline_core
global tw_read_core
global textiowrapper_write_utf8
global tw_call_io_helper_2
global tw_is_str

section .rodata

tw_mod_io:              db "_io", 0
tw_fn_make_dec:         db "_make_decoder", 0
tw_fn_make_enc:         db "_make_encoder", 0
tw_n_read1:             db "read1", 0
tw_n_decode:            db "decode", 0
tw_n_encode:            db "encode", 0
tw_n_getstate:          db "getstate", 0
tw_n_setstate:          db "setstate", 0
tw_n_reset:             db "reset", 0
tw_n_readable:          db "readable", 0
tw_n_writable:          db "writable", 0

tw_msg_uninit:          db "I/O operation on uninitialized object", 0
tw_msg_detached:        db "underlying buffer has been detached", 0
tw_msg_closed:          db "I/O operation on closed file.", 0
tw_msg_not_readable:    db "not readable", 0
tw_msg_not_writable:    db "not writable", 0
tw_msg_bad_enc_ret:     db "encoder should return a bytes object", 0
tw_msg_bad_dec_ret:     db "decoder should return a string result", 0
tw_msg_bad_buf_rd:      db "underlying read() should have returned a bytes-like object", 0

; Method names checked in Buffered.__dict__ for unshadowed fast path
tw_m_read:              db "read", 0
tw_m_read1:             db "read1", 0
tw_m_write:             db "write", 0
tw_m_flush:             db "flush", 0
tw_m_seek:              db "seek", 0
tw_m_tell:              db "tell", 0
tw_m_close:             db "close", 0
tw_m_closed:            db "closed", 0
align 8
tw_fast_buf_shadow:
    dq tw_m_read, tw_m_read1, tw_m_write, tw_m_flush
    dq tw_m_seek, tw_m_tell, tw_m_close, tw_m_closed, 0

section .text

;; ============================================================================
;; tw_is_str(rdi = Value) -> eax = 1 if str or str subclass, 0 otherwise
;; ============================================================================
DEF_FUNC tw_is_str, 8           ; + 1 push = 16, 16-aligned
    push rbx
    V_TEST_PTR rdi, rax
    ja .tis_no
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .tis_yes
    mov rdi, rax
    lea rsi, [rel str_type]
    call type_is_subtype
    pop rbx
    leave
    ret
.tis_yes:
    mov eax, 1
    pop rbx
    leave
    ret
.tis_no:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC tw_is_str

;; ============================================================================
;; tw_check_init(rdi = self) -> rax = 0 ok, -1 with ValueError
;; Fails: -1
;; ============================================================================
DEF_FUNC_BARE tw_check_init
    test dword [rdi + PyTextIOWrapperObject.t_flags], TW_OK
    jz .uninit
    xor eax, eax
    ret
.uninit:
    push rbp
    mov rbp, rsp
    and rsp, -16
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel tw_msg_uninit]
    call set_exception
    mov rax, -1
    leave
    ret
END_FUNC tw_check_init

;; ============================================================================
;; tw_check_detached(rdi = self) -> rax = buffer ptr (borrowed), or 0 with exc
;; Fails: 0
;; ============================================================================
DEF_FUNC_BARE tw_check_detached
    test dword [rdi + PyTextIOWrapperObject.t_flags], TW_OK
    jz .uninit
    mov rax, [rdi + PyTextIOWrapperObject.t_buffer]
    test rax, rax
    jz .detached
    ret
.uninit:
    push rbp
    mov rbp, rsp
    and rsp, -16
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel tw_msg_uninit]
    call set_exception
    RET_NULL
    leave
    ret
.detached:
    push rbp
    mov rbp, rsp
    and rsp, -16
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel tw_msg_detached]
    call set_exception
    RET_NULL
    leave
    ret
END_FUNC tw_check_detached

;; ============================================================================
;; tw_check_buf_fast(rdi = self, rsi = buffer) -> void
;; Probes whether buffer is exact BufferedReader/Writer/Random with no shadowed
;; I/O methods; sets TW_FAST_BUF and snapshots t_buf_dict_ver if so.
;; ============================================================================
TCBF_SELF equ 8
TCBF_DICT equ 16
TCBF_FRAME equ 16               ; + 1 push = 24? Use 24!
TCBF_FRAME_A equ 24             ; + 1 push = 32, 16-aligned
DEF_FUNC tw_check_buf_fast, TCBF_FRAME_A
    push rbx
    and dword [rdi + PyTextIOWrapperObject.t_flags], ~TW_FAST_BUF
    mov qword [rdi + PyTextIOWrapperObject.t_buf_dict_ver], 0
    V_TEST_PTR rsi, rax
    ja .tcbf_done
    mov rax, [rsi + PyObject.ob_type]
    cmp rax, [rel io_bufferedreader_type]
    je .tcbf_is_buf
    cmp rax, [rel io_bufferedwriter_type]
    je .tcbf_is_buf
    cmp rax, [rel io_bufferedrandom_type]
    jne .tcbf_done
.tcbf_is_buf:
    mov rcx, [rsi + PyBufferedObject.inst_dict]
    test rcx, rcx
    jz .tcbf_nodict
    mov [rbp - TCBF_SELF], rdi
    mov [rbp - TCBF_DICT], rcx
    lea rbx, [rel tw_fast_buf_shadow]
.tcbf_loop:
    mov rdi, [rbx]
    test rdi, rdi
    jz .tcbf_fast_dict
    call str_from_cstr_heap
    mov rdx, rax
    push rdx
    sub rsp, 8
    mov rdi, [rbp - TCBF_DICT]
    mov rsi, rdx
    call dict_get               ; err: str key hash/eq cannot fail
    mov r8, rax
    add rsp, 8
    pop rdi
    push r8
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop r8
    test r8, r8
    jnz .tcbf_done
    add rbx, 8
    jmp .tcbf_loop
.tcbf_fast_dict:
    mov rdi, [rbp - TCBF_SELF]
    mov rcx, [rbp - TCBF_DICT]
    mov rax, [rcx + PyDictObject.dk_version]
    mov [rdi + PyTextIOWrapperObject.t_buf_dict_ver], rax
    or dword [rdi + PyTextIOWrapperObject.t_flags], TW_FAST_BUF
    jmp .tcbf_done
.tcbf_nodict:
    or dword [rdi + PyTextIOWrapperObject.t_flags], TW_FAST_BUF
.tcbf_done:
    pop rbx
    leave
    ret
END_FUNC tw_check_buf_fast

;; ============================================================================
;; tw_is_fast_buf(rdi = self) -> eax = 1 if fast buffered stream still valid
;; ============================================================================
DEF_FUNC_BARE tw_is_fast_buf
    test dword [rdi + PyTextIOWrapperObject.t_flags], TW_FAST_BUF
    jz .no
    mov rcx, [rdi + PyTextIOWrapperObject.t_buffer]
    test rcx, rcx
    jz .no
    mov rax, [rcx + PyBufferedObject.inst_dict]
    test rax, rax
    jz .chk_nodict
    mov rdx, [rdi + PyTextIOWrapperObject.t_buf_dict_ver]
    cmp [rax + PyDictObject.dk_version], rdx
    jne .no
    mov eax, 1
    ret
.chk_nodict:
    cmp qword [rdi + PyTextIOWrapperObject.t_buf_dict_ver], 0
    jne .no
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret
END_FUNC tw_is_fast_buf

;; ============================================================================
;; tw_buffer_is_closed(rdi = self) -> eax = 1 closed, 0 open, -1 err
;; Fails: -1
;; ============================================================================
TBIC_NAME equ 8
TBIC_VAL  equ 16
TBIC_FRAME equ 24               ; + 1 push = 32, 16-aligned
DEF_FUNC tw_buffer_is_closed, TBIC_FRAME
    push rbx
    mov rbx, rdi
    call tw_is_fast_buf
    test eax, eax
    jz .tbic_slow
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    ; Check buffer initialized and attached
    test dword [rdi + PyBufferedObject.b_flags], BUF_OK
    jz .tbic_slow
    cmp qword [rdi + PyBufferedObject.b_raw], 0
    je .tbic_slow
    call buf_raw_is_closed      ; err: -1 propagated to caller
    pop rbx
    leave
    ret
.tbic_slow:
    lea rdi, [rel im_a_closed]
    call str_intern_cstr
    mov [rbp - TBIC_NAME], rax
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    mov rsi, rax
    call obj_getattr_raw        ; err: checked after decref
    mov [rbp - TBIC_VAL], rax
    mov rdi, [rbp - TBIC_NAME]
    call obj_decref
    mov rdi, [rbp - TBIC_VAL]
    test rdi, rdi
    jz .tbic_no_attr
    call obj_is_true            ; err: -1 propagated after decref
    mov rbx, rax
    mov rdi, [rbp - TBIC_VAL]
    DECREF_V rdi, rcx
    mov rax, rbx
    pop rbx
    leave
    ret
.tbic_no_attr:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .tbic_err
    SET_EXC exc_OSError_type, "underlying buffer has no 'closed' attribute"
.tbic_err:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC tw_buffer_is_closed

TCI_NAME  equ 8
TCI_ARG0  equ 16
TCI_ARG1  equ 24
TCI_MOD   equ 32
TCI_FN    equ 40
TCI_ARGS  equ 64                ; 2-slot argv at -64..-48
TCI_FRAME equ 72                ; + 1 push = 80, 16-aligned

;; ============================================================================
;; tw_call_io_helper_2(rdi = name cstr, rsi = arg0, rdx = arg1) -> rax or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC tw_call_io_helper_2, TCI_FRAME
    push rbx
    mov [rbp - TCI_NAME], rdi
    mov [rbp - TCI_ARG0], rsi
    mov [rbp - TCI_ARG1], rdx
    lea rdi, [rel tw_mod_io]
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    call import_module          ; err: checked after decref
    mov [rbp - TCI_MOD], rax
    mov rdi, rbx
    call obj_decref
    cmp qword [rbp - TCI_MOD], 0
    je .tci2_fail
    mov rdi, [rbp - TCI_NAME]
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, [rbp - TCI_MOD]
    mov rsi, rbx
    call obj_getattr_raw        ; err: checked after decrefs
    mov [rbp - TCI_FN], rax
    mov rdi, rbx
    call obj_decref
    mov rdi, [rbp - TCI_MOD]
    call obj_decref
    mov rbx, [rbp - TCI_FN]
    test rbx, rbx
    jz .tci2_fail
    mov rax, [rbp - TCI_ARG0]
    mov [rbp - TCI_ARGS], rax
    mov rax, [rbp - TCI_ARG1]
    mov [rbp - TCI_ARGS + 8], rax
    mov rdi, rbx
    lea rsi, [rbp - TCI_ARGS]
    mov edx, 2
    call obj_call_n             ; err: returned after decref
    mov [rbp - TCI_FN], rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rax, [rbp - TCI_FN]
    pop rbx
    leave
    ret
.tci2_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_call_io_helper_2

;; ============================================================================
;; tw_reset_decoded(rdi = self) -> void
;; ============================================================================
DEF_FUNC tw_reset_decoded, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov qword [rbx + PyTextIOWrapperObject.t_dec_pos], 0
    mov qword [rbx + PyTextIOWrapperObject.t_dec_bpos], 0
    mov rdi, [rbx + PyTextIOWrapperObject.t_dec_str]
    test rdi, rdi
    jz .trd_done
    mov qword [rbx + PyTextIOWrapperObject.t_dec_str], 0
    call obj_decref
.trd_done:
    pop rbx
    leave
    ret
END_FUNC tw_reset_decoded

;; ============================================================================
;; tw_reset_snapshot(rdi = self) -> void
;; ============================================================================
DEF_FUNC tw_reset_snapshot, 8   ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    and dword [rbx + PyTextIOWrapperObject.t_flags], ~TW_HAS_SNAPSHOT
    mov qword [rbx + PyTextIOWrapperObject.t_snapshot_flg], 0
    mov rdi, [rbx + PyTextIOWrapperObject.t_snapshot_b]
    test rdi, rdi
    jz .trs_done
    mov qword [rbx + PyTextIOWrapperObject.t_snapshot_b], 0
    call obj_decref
.trs_done:
    pop rbx
    leave
    ret
END_FUNC tw_reset_snapshot

;; ============================================================================
;; tw_get_decoder(rdi = self) -> rax = borrowed decoder (stored in t_decoder) or 0
;; Fails: 0
;; Lazily constructs _io._make_decoder(encoding, errors) and wraps it in
;; IncrementalNewlineDecoder when universal newlines are enabled.
;; ============================================================================
TGD_DEC   equ 8
TGD_ARGS  equ 32                ; 2-slot argv at -32..-16
TGD_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL tw_get_decoder, TGD_FRAME
    push rbx
    mov rbx, rdi
    mov rax, [rbx + PyTextIOWrapperObject.t_decoder]
    test rax, rax
    jnz .tgd_ret

    lea rdi, [rel tw_fn_make_dec]
    mov rsi, [rbx + PyTextIOWrapperObject.t_encoding]
    mov rdx, [rbx + PyTextIOWrapperObject.t_errors]
    call tw_call_io_helper_2
    ERR_NULL .tgd_fail
    mov [rbp - TGD_DEC], rax

    ; Wrap in IncrementalNewlineDecoder if universal newlines (TW_NL_NONE or TW_NL_EMPTY)
    mov ecx, [rbx + PyTextIOWrapperObject.t_nl_mode]
    cmp ecx, TW_NL_EMPTY
    ja .tgd_store
    mov [rbp - TGD_ARGS], rax
    lea rdx, [rel bool_false]
    cmp ecx, TW_NL_NONE
    jne .tgd_wrap_call
    lea rdx, [rel bool_true]
.tgd_wrap_call:
    mov [rbp - TGD_ARGS + 8], rdx
    mov rdi, [rel io_nldecoder_type]
    lea rsi, [rbp - TGD_ARGS]
    mov edx, 2
    call obj_call_n             ; err: checked after releasing inner decoder
    mov rdx, rax
    push rdx
    sub rsp, 8
    mov rdi, [rbp - TGD_DEC]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .tgd_fail

.tgd_store:
    mov [rbx + PyTextIOWrapperObject.t_decoder], rax
.tgd_ret:
    pop rbx
    leave
    ret
.tgd_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_get_decoder

;; ============================================================================
;; tw_materialize_decoder(rdi = self) -> rax = borrowed decoder or 0
;; Fails: 0
;; If the inline fast decoder was active (t_decoder == NULL), constructs
;; t_decoder and transfers (t_utf8_carry, t_pending_cr, t_seennl) into it.
;; ============================================================================
TMD_TUP   equ 8
TMD_BYTES equ 16
TMD_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC tw_materialize_decoder, TMD_FRAME
    push rbx
    mov rbx, rdi
    mov rax, [rbx + PyTextIOWrapperObject.t_decoder]
    test rax, rax
    jnz .tmd_done
    call tw_get_decoder
    ERR_NULL .tmd_fail

    ; Transfer inline fast state (carry bytes + pendingcr + seennl) if any!
    movzx ecx, byte [rbx + PyTextIOWrapperObject.t_utf8_clen]
    movzx edx, byte [rbx + PyTextIOWrapperObject.t_pending_cr]
    mov r8d, [rbx + PyTextIOWrapperObject.t_seennl]
    ; If wrapped in IncrementalNewlineDecoder, copy seennl directly
    mov rax, [rbx + PyTextIOWrapperObject.t_decoder]
    mov r9, [rax + PyObject.ob_type]
    cmp r9, [rel io_nldecoder_type]
    jne .tmd_chk_state
    mov [rax + PyNLDecoderObject.nld_seennl], r8d
.tmd_chk_state:
    test ecx, ecx
    jnz .tmd_set_state
    test edx, edx
    jz .tmd_clear_inline
.tmd_set_state:
    lea rdi, [rbx + PyTextIOWrapperObject.t_utf8_carry]
    mov esi, ecx
    call bytes_from_data
    mov [rbp - TMD_BYTES], rax
    mov edi, 2
    call tuple_new
    mov [rbp - TMD_TUP], rax
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - TMD_BYTES]
    mov [rdx], rcx
    movzx ecx, byte [rbx + PyTextIOWrapperObject.t_pending_cr]
    V_PACK_I64 rcx, r8
    mov [rdx + 8], rcx
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    lea rsi, [rel tw_n_setstate]
    mov rdx, rax
    call buf_call_method_1      ; err: checked after releasing tuple
    push rax
    sub rsp, 8
    mov rdi, [rbp - TMD_TUP]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .tmd_fail
    DECREF_V rax, rcx
.tmd_clear_inline:
    mov byte [rbx + PyTextIOWrapperObject.t_utf8_clen], 0
    mov byte [rbx + PyTextIOWrapperObject.t_pending_cr], 0
    mov rax, [rbx + PyTextIOWrapperObject.t_decoder]
.tmd_done:
    pop rbx
    leave
    ret
.tmd_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_materialize_decoder

;; ============================================================================
;; tw_get_encoder(rdi = self) -> rax = borrowed encoder (stored in t_encoder) or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC tw_get_encoder, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rax, [rbx + PyTextIOWrapperObject.t_encoder]
    test rax, rax
    jnz .tge_ret
    lea rdi, [rel tw_fn_make_enc]
    mov rsi, [rbx + PyTextIOWrapperObject.t_encoding]
    mov rdx, [rbx + PyTextIOWrapperObject.t_errors]
    call tw_call_io_helper_2
    ERR_NULL .tge_fail
    mov [rbx + PyTextIOWrapperObject.t_encoder], rax
.tge_ret:
    pop rbx
    leave
    ret
.tge_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tw_get_encoder

;; ============================================================================
;; tw_writeflush(rdi = self) -> rax = 0 ok, -1 err
;; Fails: -1
;; Atomically steals t_pending_buf under OBJ_LOCK and flushes it into t_buffer
;; in a loop until t_pending_len == 0 (handles concurrent writes and reentrant
;; writes during buffer.write without double-sending or losing data). Recycles
;; the stolen buffer back into t_pending_buf when uncontended (zero extra alloc).
;; ============================================================================
TWF_CAP   equ 8
TWF_OBJ   equ 16
TWF_ERR   equ 24
TWF_FRAME equ 40                ; + 3 pushes = 64, 16-aligned
DEF_FUNC tw_writeflush, TWF_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
.twf_loop:
    OBJ_LOCK rbx
    mov r13, [rbx + PyTextIOWrapperObject.t_pending_len]
    test r13, r13
    jz .twf_unlock_ok
    mov r12, [rbx + PyTextIOWrapperObject.t_pending_buf]
    mov rax, [rbx + PyTextIOWrapperObject.t_pending_cap]
    mov [rbp - TWF_CAP], rax
    mov qword [rbx + PyTextIOWrapperObject.t_pending_buf], 0
    mov qword [rbx + PyTextIOWrapperObject.t_pending_len], 0
    mov qword [rbx + PyTextIOWrapperObject.t_pending_cap], 0
    OBJ_UNLOCK rbx

    mov qword [rbp - TWF_ERR], 0
    mov rdi, rbx
    call tw_is_fast_buf
    test eax, eax
    jz .twf_slow

    ; Fast native buffered write!
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    mov rsi, r12
    mov rdx, r13
    call buf_write_raw_bytes    ; err: checked via TWF_ERR after recycling buffer
    cmp rax, -1
    jne .twf_recycle
    mov qword [rbp - TWF_ERR], 1
    jmp .twf_recycle

.twf_slow:
    mov rdi, r12
    mov rsi, r13
    call bytes_from_data
    mov [rbp - TWF_OBJ], rax
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    lea rsi, [rel im_n_write]
    mov rdx, rax
    call buf_call_method_1      ; err: checked via TWF_ERR after decref+recycle
    mov r13, rax
    mov rdi, [rbp - TWF_OBJ]
    call obj_decref
    test r13, r13
    jz .twf_slow_err
    DECREF_V r13, rcx
    jmp .twf_recycle
.twf_slow_err:
    mov qword [rbp - TWF_ERR], 1

.twf_recycle:
    OBJ_LOCK rbx
    cmp qword [rbx + PyTextIOWrapperObject.t_pending_buf], 0
    jne .twf_unlock_free
    mov [rbx + PyTextIOWrapperObject.t_pending_buf], r12
    mov rax, [rbp - TWF_CAP]
    mov [rbx + PyTextIOWrapperObject.t_pending_cap], rax
    OBJ_UNLOCK rbx
    jmp .twf_after_rec
.twf_unlock_free:
    OBJ_UNLOCK rbx
    mov rdi, r12
    call ap_free
.twf_after_rec:
    cmp qword [rbp - TWF_ERR], 0
    jne .twf_fail
    ; Loop if a reentrant or concurrent write appended more pending bytes
    jmp .twf_loop

.twf_unlock_ok:
    OBJ_UNLOCK rbx
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
.twf_fail:
    mov rax, -1
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tw_writeflush

;; ============================================================================
;; tw_pending_append(rdi = self, rsi = src, rdx = len) -> rax = 0 ok, -1 OOM
;; Appends bytes to t_pending_buf under OBJ_LOCK (doubling growth from 8192).
;; ============================================================================
TPA_SRC   equ 8
TPA_LEN   equ 16
TPA_FRAME equ 16                ; + 1 push = 24? Use 24!
TPA_FRAME_A equ 24              ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL tw_pending_append, TPA_FRAME_A
    push rbx
    mov rbx, rdi
    mov [rbp - TPA_SRC], rsi
    mov [rbp - TPA_LEN], rdx
    OBJ_LOCK rbx
    mov rax, [rbx + PyTextIOWrapperObject.t_pending_len]
    lea rcx, [rax + rdx]
    cmp rcx, [rbx + PyTextIOWrapperObject.t_pending_cap]
    jle .tpa_copy
    mov r8, [rbx + PyTextIOWrapperObject.t_pending_cap]
    test r8, r8
    jnz .tpa_grow
    mov r8d, 8192
.tpa_grow:
    cmp r8, rcx
    jge .tpa_realloc
    add r8, r8
    jmp .tpa_grow
.tpa_realloc:
    mov rdi, [rbx + PyTextIOWrapperObject.t_pending_buf]
    mov rsi, r8
    push r8
    sub rsp, 8
    call ap_realloc
    add rsp, 8
    pop r8
    test rax, rax
    jz .tpa_oom
    mov [rbx + PyTextIOWrapperObject.t_pending_buf], rax
    mov [rbx + PyTextIOWrapperObject.t_pending_cap], r8
.tpa_copy:
    mov rax, [rbx + PyTextIOWrapperObject.t_pending_len]
    mov rdi, [rbx + PyTextIOWrapperObject.t_pending_buf]
    add rdi, rax
    mov rsi, [rbp - TPA_SRC]
    mov rdx, [rbp - TPA_LEN]
    add [rbx + PyTextIOWrapperObject.t_pending_len], rdx
    cmp rdx, 8
    ja .tpa_memcpy
    xor ecx, ecx
.tpa_tiny:
    cmp rcx, rdx
    jge .tpa_ok
    mov r8b, [rsi + rcx]
    mov [rdi + rcx], r8b
    inc rcx
    jmp .tpa_tiny
.tpa_memcpy:
    call ap_memcpy
.tpa_ok:
    OBJ_UNLOCK rbx
    xor eax, eax
    pop rbx
    leave
    ret
.tpa_oom:
    OBJ_UNLOCK rbx
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC tw_pending_append

;; ============================================================================
;; textiowrapper_write_utf8(rdi = self, rsi = utf8_ptr, rdx = nbytes,
;;                          rcx = nchars, r8 = str_obj_or_0)
;;   -> rax = nchars (>= 0) on success, -1 on error
;; Fails: -1
;; Core write path shared by TextIOWrapper.write() and Phase 4 builtin_print.
;; ============================================================================
TWW_SELF  equ 8
TWW_DATA  equ 16
TWW_NBYT  equ 24
TWW_NCHR  equ 32
TWW_STRO  equ 40
TWW_TMP   equ 48                ; malloc'd newline-translated buffer (or 0)
TWW_ENCB  equ 56                ; owned encoded PyBytesObject* (or 0)
TWW_FLUSH equ 64                ; bit 0 = needflush, bit 1 = flush_buf
TWW_ARGS  equ 88                ; 3-slot argv for str_method_encode
TWW_FRAME equ 96                ; + 3 pushes = 120? Wait: 96+24 = 120 -> use 104!
TWW_FRAME_A equ 104             ; + 3 pushes = 128, 16-aligned
DEF_FUNC textiowrapper_write_utf8, TWW_FRAME_A
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - TWW_SELF], rdi
    mov [rbp - TWW_DATA], rsi
    mov [rbp - TWW_NBYT], rdx
    mov [rbp - TWW_NCHR], rcx
    mov [rbp - TWW_STRO], r8
    mov qword [rbp - TWW_TMP], 0
    mov qword [rbp - TWW_ENCB], 0
    mov qword [rbp - TWW_FLUSH], 0

    ; --- ULTRA-FAST PATH ---
    ; Conditions:
    ;   - TW_OK, TW_FAST_BUF, not TW_LINE_BUF, not TW_WRITE_THROUGH, not TW_HAS_SNAPSHOT
    ;   - t_fast_enc != 0 (utf-8 / ascii / latin-1), t_encoder == 0, t_decoder == 0
    ;   - t_nl_mode <= TW_NL_LF (no \n -> \r / \r\n write translation)
    ;   - nbytes == nchars (pure ASCII: UTF-8 == ASCII == Latin-1!)
    mov eax, [rbx + PyTextIOWrapperObject.t_flags]
    and eax, (TW_OK | TW_FAST_BUF | TW_LINE_BUF | TW_WRITE_THROUGH | TW_HAS_SNAPSHOT)
    cmp eax, (TW_OK | TW_FAST_BUF)
    jne .tww_general
    cmp dword [rbx + PyTextIOWrapperObject.t_fast_enc], 0
    je .tww_general
    cmp dword [rbx + PyTextIOWrapperObject.t_nl_mode], TW_NL_LF
    ja .tww_general
    cmp qword [rbx + PyTextIOWrapperObject.t_encoder], 0
    jne .tww_general
    cmp qword [rbx + PyTextIOWrapperObject.t_decoder], 0
    jne .tww_general
    cmp rdx, rcx
    jne .tww_general            ; non-ASCII -> general path

    ; Verify fast buffer still valid and writable and open
    mov rdi, rbx
    call tw_is_fast_buf
    test eax, eax
    jz .tww_general
    mov r12, [rbx + PyTextIOWrapperObject.t_buffer]
    test dword [r12 + PyBufferedObject.b_flags], BUF_WRITABLE
    jz .tww_general
    mov r13, [r12 + PyBufferedObject.b_raw]
    test r13, r13
    jz .tww_general
    test dword [r12 + PyBufferedObject.b_flags], BUF_FAST_FILEIO
    jz .tww_general
    test qword [r13 + PyFileIOObject.fio_flags], FIO_OPEN
    jz .tww_general

    ; Fast append directly into t_pending_buf!
    mov rdx, [rbp - TWW_NBYT]
    test rdx, rdx
    jz .tww_ret_nchr
    cmp rdx, [rbx + PyTextIOWrapperObject.t_chunk_size]
    jge .tww_fast_large

    mov rdi, rbx
    mov rsi, [rbp - TWW_DATA]
    call tw_pending_append
    test rax, rax
    js .tww_oom
    mov rax, [rbx + PyTextIOWrapperObject.t_pending_len]
    cmp rax, [rbx + PyTextIOWrapperObject.t_chunk_size]
    jl .tww_ret_nchr
    mov rdi, rbx
    call tw_writeflush
    ERR_M1 .tww_fail
    jmp .tww_ret_nchr

.tww_fast_large:
    mov rdi, rbx
    call tw_writeflush
    ERR_M1 .tww_fail
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    mov rsi, [rbp - TWW_DATA]
    mov rdx, [rbp - TWW_NBYT]
    call buf_write_raw_bytes
    ERR_M1 .tww_fail
    jmp .tww_ret_nchr

.tww_general:
    ; Full validated write path
    mov rdi, rbx
    call tw_check_detached
    ERR_NULL .tww_fail
    mov rdi, rbx
    call tw_buffer_is_closed
    ERR_M1 .tww_fail
    test eax, eax
    jnz .tww_closed

    ; Check buffer writable (fast for exact buffered, else call writable())
    mov rdi, rbx
    call tw_is_fast_buf
    test eax, eax
    jz .tww_chk_writable_slow
    mov rcx, [rbx + PyTextIOWrapperObject.t_buffer]
    test dword [rcx + PyBufferedObject.b_flags], BUF_WRITABLE
    jz .tww_not_writable
    jmp .tww_writable_ok
.tww_chk_writable_slow:
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    lea rsi, [rel tw_n_writable]
    call buf_call_method_0
    ERR_NULL .tww_fail
    mov r12, rax
    mov rdi, r12
    call obj_is_true            ; err: -1 checked after decref
    mov r13, rax
    mov rdi, r12
    DECREF_V rdi, rcx
    cmp r13, -1
    je .tww_fail
    test r13, r13
    jz .tww_not_writable

.tww_writable_ok:
    ; Detect '\n' / '\r' for line_buffering and write newline translation
    mov r12, [rbp - TWW_DATA]
    mov r13, [rbp - TWW_NBYT]
    ; Check line_buffering flush condition: has '\n' or '\r'
    xor eax, eax
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_WRITE_THROUGH
    jz .tww_chk_lb
    or eax, 1                   ; needflush
.tww_chk_lb:
    mov [rbp - TWW_FLUSH], rax
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_LINE_BUF
    jz .tww_chk_nl_trans
    mov rdi, r12
    xor esi, esi
    mov rdx, r13
    mov ecx, 10
    call tw_scan_byte
    cmp rax, -1
    jne .tww_set_flush_buf
    mov rdi, r12
    xor esi, esi
    mov rdx, r13
    mov ecx, 13
    call tw_scan_byte
    cmp rax, -1
    je .tww_chk_nl_trans
.tww_set_flush_buf:
    or qword [rbp - TWW_FLUSH], 3 ; needflush | flush_buf

.tww_chk_nl_trans:
    ; Translate '\n' -> '\r' (TW_NL_CR) or '\r\n' (TW_NL_CRLF) if needed
    mov eax, [rbx + PyTextIOWrapperObject.t_nl_mode]
    cmp eax, TW_NL_CR
    je .tww_trans_cr
    cmp eax, TW_NL_CRLF
    je .tww_trans_crlf
    jmp .tww_encode

.tww_trans_cr:
    mov rdi, r12
    xor esi, esi
    mov rdx, r13
    mov ecx, 10
    call tw_scan_byte
    cmp rax, -1
    je .tww_encode
    mov rdi, r13
    call ap_malloc
    mov [rbp - TWW_TMP], rax
    xor ecx, ecx
.tww_cr_lp:
    cmp rcx, r13
    jge .tww_cr_done
    mov dl, [r12 + rcx]
    cmp dl, 10
    jne .tww_cr_put
    mov dl, 13
.tww_cr_put:
    mov [rax + rcx], dl
    inc rcx
    jmp .tww_cr_lp
.tww_cr_done:
    mov r12, rax
    mov qword [rbp - TWW_STRO], 0 ; translated -> str_obj no longer matches
    jmp .tww_encode

.tww_trans_crlf:
    ; Count '\n'
    xor ecx, ecx
    xor r8d, r8d
.tww_crlf_cnt:
    cmp rcx, r13
    jge .tww_crlf_cnt_done
    cmp byte [r12 + rcx], 10
    jne .tww_crlf_cnext
    inc r8
.tww_crlf_cnext:
    inc rcx
    jmp .tww_crlf_cnt
.tww_crlf_cnt_done:
    test r8, r8
    jz .tww_encode
    lea rdi, [r13 + r8]
    call ap_malloc
    mov [rbp - TWW_TMP], rax
    xor ecx, ecx
    xor edx, edx
.tww_crlf_lp:
    cmp rcx, r13
    jge .tww_crlf_done
    mov r9b, [r12 + rcx]
    cmp r9b, 10
    jne .tww_crlf_lit
    mov byte [rax + rdx], 13
    mov byte [rax + rdx + 1], 10
    add rdx, 2
    inc rcx
    jmp .tww_crlf_lp
.tww_crlf_lit:
    mov [rax + rdx], r9b
    inc rdx
    inc rcx
    jmp .tww_crlf_lp
.tww_crlf_done:
    mov r12, rax
    mov r13, rdx
    mov qword [rbp - TWW_STRO], 0

.tww_encode:
    ; r12 = UTF-8 bytes to encode, r13 = byte length
    ; Fast encode path: t_fast_enc != 0 and t_encoder == NULL
    cmp dword [rbx + PyTextIOWrapperObject.t_fast_enc], 0
    je .tww_enc_custom
    cmp qword [rbx + PyTextIOWrapperObject.t_encoder], 0
    jne .tww_enc_custom

    ; Check if all bytes in r12[0..r13) are ASCII (SSE2)
    xor ecx, ecx
.tww_asc_vec:
    lea r8, [rcx + 16]
    cmp r8, r13
    ja .tww_asc_scal
    movdqu xmm0, [r12 + rcx]
    pmovmskb eax, xmm0
    test eax, eax
    jnz .tww_enc_via_str
    mov rcx, r8
    jmp .tww_asc_vec
.tww_asc_scal:
    cmp rcx, r13
    jge .tww_have_bytes         ; pure ASCII: r12/r13 are already encoded bytes!
    test byte [r12 + rcx], 0x80
    jnz .tww_enc_via_str
    inc rcx
    jmp .tww_asc_scal

.tww_enc_via_str:
    ; Build/reuse str and call str_method_encode(s, encoding, errors)
    mov rax, [rbp - TWW_STRO]
    test rax, rax
    jnz .tww_evs_have_str
    mov rdi, r12
    mov rsi, r13
    call tw_utf8_count_cp
    mov rdi, r13
    mov rsi, rax
    call str_alloc_bytes
    mov r8, rax
    lea rdi, [r8 + PyStrObject.data]
    mov rsi, r12
    mov rdx, r13
    push r8
    sub rsp, 8
    call ap_memcpy
    add rsp, 8
    pop rax
    mov [rbp - TWW_ARGS], rax
    mov r12, rax                ; mark owned in r12
    jmp .tww_evs_call
.tww_evs_have_str:
    mov [rbp - TWW_ARGS], rax
    xor r12d, r12d              ; not owned
.tww_evs_call:
    mov rax, [rbx + PyTextIOWrapperObject.t_encoding]
    mov [rbp - TWW_ARGS + 8], rax
    mov rax, [rbx + PyTextIOWrapperObject.t_errors]
    mov [rbp - TWW_ARGS + 16], rax
    lea rdi, [rbp - TWW_ARGS]
    mov esi, 3
    call str_method_encode      ; err: checked after releasing temp str
    mov r13, rax
    test r12, r12
    jz .tww_evs_chk
    mov rdi, r12
    call obj_decref
.tww_evs_chk:
    test r13, r13
    jz .tww_fail
    mov [rbp - TWW_ENCB], r13
    lea r12, [r13 + PyBytesObject.data]
    mov r13, [r13 + PyBytesObject.ob_size]
    jmp .tww_have_bytes

.tww_enc_custom:
    ; Call self._get_encoder().encode(str)
    mov rdi, rbx
    call tw_get_encoder
    ERR_NULL .tww_fail
    mov rax, [rbp - TWW_STRO]
    test rax, rax
    jnz .tww_ec_have_str
    mov rdi, r12
    mov rsi, r13
    call tw_utf8_count_cp
    mov rdi, r13
    mov rsi, rax
    call str_alloc_bytes
    mov r8, rax
    lea rdi, [r8 + PyStrObject.data]
    mov rsi, r12
    mov rdx, r13
    push r8
    sub rsp, 8
    call ap_memcpy
    add rsp, 8
    pop rax
    mov r12, rax                ; owned temp str
    jmp .tww_ec_call
.tww_ec_have_str:
    mov r12, rax
    INCREF r12
.tww_ec_call:
    mov rdi, [rbx + PyTextIOWrapperObject.t_encoder]
    lea rsi, [rel tw_n_encode]
    mov rdx, r12
    call buf_call_method_1      ; err: checked after decref
    mov r13, rax
    mov rdi, r12
    call obj_decref
    test r13, r13
    jz .tww_fail
    ; Verify encoder returned bytes
    V_TEST_PTR r13, rax
    ja .tww_bad_enc_ret
    mov rax, [r13 + PyObject.ob_type]
    IS_TYPE rax, bytes_type
    je .tww_ec_bytes_ok
    mov rdi, rax
    lea rsi, [rel bytes_type]
    call type_is_subtype
    test eax, eax
    jz .tww_bad_enc_ret
.tww_ec_bytes_ok:
    mov [rbp - TWW_ENCB], r13
    lea r12, [r13 + PyBytesObject.data]
    mov r13, [r13 + PyBytesObject.ob_size]

.tww_have_bytes:
    ; r12 = encoded byte ptr, r13 = encoded byte length
    test r13, r13
    jz .tww_empty_encoded
    cmp r13, [rbx + PyTextIOWrapperObject.t_chunk_size]
    jge .tww_write_big
    ; Append to pending buffer
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call tw_pending_append
    test rax, rax
    js .tww_oom
    mov rax, [rbx + PyTextIOWrapperObject.t_pending_len]
    cmp rax, [rbx + PyTextIOWrapperObject.t_chunk_size]
    jge .tww_do_flush
    test qword [rbp - TWW_FLUSH], 1
    jz .tww_post_write
.tww_do_flush:
    mov rdi, rbx
    call tw_writeflush
    ERR_M1 .tww_fail
    test qword [rbp - TWW_FLUSH], 2
    jz .tww_post_write
    jmp .tww_flush_buffer

.tww_write_big:
    mov rdi, rbx
    call tw_writeflush
    ERR_M1 .tww_fail
    mov rdi, rbx
    call tw_is_fast_buf
    test eax, eax
    jz .tww_wb_slow
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    mov rsi, r12
    mov rdx, r13
    call buf_write_raw_bytes
    ERR_M1 .tww_fail
    jmp .tww_wb_post
.tww_wb_slow:
    mov rdi, r12
    mov rsi, r13
    call bytes_from_data
    push rax
    sub rsp, 8
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    lea rsi, [rel im_n_write]
    mov rdx, rax
    call buf_call_method_1      ; err: checked after decref
    mov r12, rax
    add rsp, 8
    pop rdi
    call obj_decref
    test r12, r12
    jz .tww_fail
    DECREF_V r12, rcx
.tww_wb_post:
    test qword [rbp - TWW_FLUSH], 2
    jz .tww_post_write
    jmp .tww_flush_buffer

.tww_empty_encoded:
    test qword [rbp - TWW_FLUSH], 2
    jz .tww_post_write
    mov rdi, rbx
    call tw_writeflush
    ERR_M1 .tww_fail

.tww_flush_buffer:
    mov rdi, rbx
    call tw_is_fast_buf
    test eax, eax
    jz .tww_fb_slow
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    call buf_flush_native
    ERR_M1 .tww_fail
    jmp .tww_post_write
.tww_fb_slow:
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    lea rsi, [rel im_n_flush]
    call buf_call_method_0
    ERR_NULL .tww_fail
    DECREF_V rax, rcx

.tww_post_write:
    ; Invalidate decoded buffer, snapshot, and decoder on write
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_HAS_SNAPSHOT
    jz .tww_pw_dec
    mov rdi, rbx
    call tw_reset_decoded
    mov rdi, rbx
    call tw_reset_snapshot
.tww_pw_dec:
    mov byte [rbx + PyTextIOWrapperObject.t_utf8_clen], 0
    mov byte [rbx + PyTextIOWrapperObject.t_pending_cr], 0
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    test rdi, rdi
    jz .tww_cleanup_ok
    lea rsi, [rel tw_n_reset]
    call buf_call_method_0
    ERR_NULL .tww_fail
    DECREF_V rax, rcx

.tww_cleanup_ok:
    mov rdi, [rbp - TWW_ENCB]
    test rdi, rdi
    jz .tww_free_tmp_ok
    call obj_decref
.tww_free_tmp_ok:
    mov rdi, [rbp - TWW_TMP]
    test rdi, rdi
    jz .tww_ret_nchr
    call ap_free
.tww_ret_nchr:
    mov rax, [rbp - TWW_NCHR]
    pop r13
    pop r12
    pop rbx
    leave
    ret

.tww_bad_enc_ret:
    mov rdi, r13
    DECREF_V rdi, rcx
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel tw_msg_bad_enc_ret]
    call set_exception
    jmp .tww_fail
.tww_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel tw_msg_closed]
    call set_exception
    jmp .tww_fail
.tww_not_writable:
    mov rdi, [rel io_unsupported_type]
    lea rsi, [rel tw_msg_not_writable]
    call set_exception
    jmp .tww_fail
.tww_oom:
    SET_EXC exc_OSError_type, "out of memory"
.tww_fail:
    mov rdi, [rbp - TWW_ENCB]
    test rdi, rdi
    jz .tww_free_tmp_fail
    call obj_decref
.tww_free_tmp_fail:
    mov rdi, [rbp - TWW_TMP]
    test rdi, rdi
    jz .tww_ret_m1
    call ap_free
.tww_ret_m1:
    mov rax, -1
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC textiowrapper_write_utf8

;; ============================================================================
;; tw_read_chunk(rdi = self) -> eax = 1 got data (not EOF), 0 EOF, -1 error
;; Fails: -1
;; Reads one chunk from t_buffer, decodes into t_dec_str, and records snapshot
;; when TW_TELLING is set.
;; ============================================================================
TRC_SELF   equ 8
TRC_RAW    equ 16               ; malloc'd scratch for fast buf read
TRC_LEN    equ 24               ; bytes read
TRC_EOF    equ 32               ; 1 if EOF
TRC_PFLG   equ 40               ; prev dec_flags (if telling)
TRC_PBUF   equ 48               ; prev dec_buffer bytes (if telling, generic)
TRC_INOBJ  equ 56               ; input_chunk object (generic path)
TRC_VIEW   equ 152              ; Py_buffer (96 bytes at -152..-56)
TRC_FRAME  equ 160              ; + 2 pushes = 176, 16-aligned
DEF_FUNC_LOCAL tw_read_chunk, TRC_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - TRC_SELF], rdi
    mov qword [rbp - TRC_RAW], 0
    mov qword [rbp - TRC_PBUF], 0
    mov qword [rbp - TRC_INOBJ], 0

    or dword [rbx + PyTextIOWrapperObject.t_flags], TW_HAS_READ

    ; --- FAST PATH ---
    ; Inline native utf-8/ascii/latin-1 strict decoder + exact buffered stream!
    cmp dword [rbx + PyTextIOWrapperObject.t_fast_enc], 0
    je .trc_generic
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_STRICT_ERR
    jz .trc_generic
    cmp qword [rbx + PyTextIOWrapperObject.t_decoder], 0
    jne .trc_generic
    mov rdi, rbx
    call tw_is_fast_buf
    test eax, eax
    jz .trc_generic

    ; Allocate chunk read scratch
    mov rdi, [rbx + PyTextIOWrapperObject.t_chunk_size]
    test rdi, rdi
    jg .trc_sz_ok
    mov edi, 8192
.trc_sz_ok:
    mov r12, rdi
    call ap_malloc
    mov [rbp - TRC_RAW], rax

    ; Read directly from PyBufferedObject into scratch!
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    mov rsi, rax
    mov rdx, r12
    call buf_read1_into_buf     ; err: -1 / -2 checked below
    cmp rax, -2
    je .trc_fast_eagain
    test rax, rax
    js .trc_fail
    mov [rbp - TRC_LEN], rax
    xor ecx, ecx
    test rax, rax
    setz cl
    mov [rbp - TRC_EOF], rcx

    ; Snapshot BEFORE decoding if TW_TELLING is set!
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_TELLING
    jz .trc_fast_decode
    movzx ecx, byte [rbx + PyTextIOWrapperObject.t_pending_cr]
    mov [rbp - TRC_PFLG], rcx
    movzx r8d, byte [rbx + PyTextIOWrapperObject.t_utf8_clen]
    mov r9, [rbp - TRC_LEN]
    lea rdi, [r8 + r9]
    call bytes_new
    mov [rbp - TRC_PBUF], rax
    lea rdi, [rax + PyBytesObject.data]
    xor ecx, ecx
    movzx r8d, byte [rbx + PyTextIOWrapperObject.t_utf8_clen]
.trc_snap_carry:
    cmp ecx, r8d
    jge .trc_snap_in
    mov dl, [rbx + PyTextIOWrapperObject.t_utf8_carry + rcx]
    mov [rdi + rcx], dl
    inc ecx
    jmp .trc_snap_carry
.trc_snap_in:
    mov rdx, [rbp - TRC_LEN]
    test rdx, rdx
    jz .trc_fast_decode
    add rdi, r8
    mov rsi, [rbp - TRC_RAW]
    call ap_memcpy

.trc_fast_decode:
    mov rdi, rbx
    mov rsi, [rbp - TRC_RAW]
    mov rdx, [rbp - TRC_LEN]
    mov ecx, [rbp - TRC_EOF]
    call tw_fast_decode_bytes
    ERR_NULL .trc_fail
    mov r12, rax

    ; Install decoded string
    mov rdi, rbx
    call tw_reset_decoded
    mov [rbx + PyTextIOWrapperObject.t_dec_str], r12

    ; Install snapshot if TW_TELLING
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_TELLING
    jz .trc_fast_done
    mov rdi, rbx
    call tw_reset_snapshot
    mov rax, [rbp - TRC_PBUF]
    mov qword [rbp - TRC_PBUF], 0
    mov [rbx + PyTextIOWrapperObject.t_snapshot_b], rax
    mov rax, [rbp - TRC_PFLG]
    mov [rbx + PyTextIOWrapperObject.t_snapshot_flg], rax
    or dword [rbx + PyTextIOWrapperObject.t_flags], TW_HAS_SNAPSHOT

.trc_fast_done:
    mov rdi, [rbp - TRC_RAW]
    call ap_free
    mov eax, 1
    sub eax, [rbp - TRC_EOF]    ; 1 if not eof, 0 if eof
    pop r12
    pop rbx
    leave
    ret

.trc_fast_eagain:
    ; Non-blocking None: treat as empty non-EOF (0)
    mov rdi, rbx
    call tw_reset_decoded
    mov rdi, [rbp - TRC_RAW]
    call ap_free
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.trc_generic:
    ; Generic path: materialize decoder, call buffer.read1/read, decode
    mov rdi, rbx
    call tw_materialize_decoder
    ERR_NULL .trc_fail

    ; If telling, call decoder.getstate() BEFORE reading!
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_TELLING
    jz .trc_gen_read
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    lea rsi, [rel tw_n_getstate]
    call buf_call_method_0
    ERR_NULL .trc_fail
    mov r12, rax
    mov rdx, [r12 + PyTupleObject.ob_item]
    mov rax, [rdx]
    INCREF_V rax, rcx
    mov [rbp - TRC_PBUF], rax
    mov rdi, [rdx + 8]
    extern obj_as_index
    call obj_as_index
    ERR_M1 .trc_gen_drop_st
    mov [rbp - TRC_PFLG], rax
    mov rdi, r12
    call obj_decref
    jmp .trc_gen_read
.trc_gen_drop_st:
    mov rdi, r12
    call obj_decref
    jmp .trc_fail

.trc_gen_read:
    mov rdx, [rbx + PyTextIOWrapperObject.t_chunk_size]
    V_PACK_I64 rdx, rcx
    push rdx
    sub rsp, 8
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    lea rsi, [rel im_n_read]
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_HAS_READ1
    jz .trc_gen_call_rd
    lea rsi, [rel tw_n_read1]
.trc_gen_call_rd:
    call buf_call_method_1      ; err: checked after decref
    mov [rbp - TRC_INOBJ], rax
    add rsp, 8
    pop rcx
    DECREF_V rcx, rdx
    mov r12, [rbp - TRC_INOBJ]
    test r12, r12
    jz .trc_fail

    ; Handle non-blocking None -> treat as empty b""
    IS_NONE r12
    jne .trc_gen_chk_buf
    xor edi, edi
    call bytes_new
    mov [rbp - TRC_INOBJ], rax
    mov r12, rax

.trc_gen_chk_buf:
    ; Verify bytes-like object via PyObject_GetBuffer and convert to bytes if needed
    mov rdi, r12
    lea rsi, [rbp - TRC_VIEW]
    xor edx, edx
    call PyObject_GetBuffer
    ERR_M1 .trc_bad_buf_rd
    mov rcx, [rbp - TRC_VIEW + Py_buffer.len]
    xor eax, eax
    test rcx, rcx
    setz al
    mov [rbp - TRC_EOF], rax

    ; Ensure TRC_INOBJ is a bytes object for snapshot concatenation
    mov rdi, [rbp - TRC_VIEW + Py_buffer.buf]
    mov rsi, rcx
    call bytes_from_data
    mov r12, rax
    lea rdi, [rbp - TRC_VIEW]
    call PyBuffer_Release
    mov rdi, [rbp - TRC_INOBJ]
    DECREF_V rdi, rcx
    mov [rbp - TRC_INOBJ], r12

    ; Call decoder.decode(input_chunk, eof)
    mov rdi, [rbx + PyTextIOWrapperObject.t_decoder]
    lea rsi, [rel tw_n_decode]
    mov rdx, r12
    lea rcx, [rel bool_false]
    cmp qword [rbp - TRC_EOF], 0
    je .trc_gen_dec_call
    lea rcx, [rel bool_true]
.trc_gen_dec_call:
    call buf_call_method_2
    ERR_NULL .trc_fail
    mov r12, rax
    mov rdi, r12
    call tw_is_str
    test eax, eax
    jz .trc_bad_dec_ret

    mov rdi, rbx
    call tw_reset_decoded
    mov [rbx + PyTextIOWrapperObject.t_dec_str], r12

    ; Update snapshot if telling: (dec_flags, dec_buffer + input_chunk)
    test dword [rbx + PyTextIOWrapperObject.t_flags], TW_TELLING
    jz .trc_gen_done
    mov r8, [rbp - TRC_PBUF]
    mov r9, [rbp - TRC_INOBJ]
    mov rcx, [r8 + PyBytesObject.ob_size]
    add rcx, [r9 + PyBytesObject.ob_size]
    mov rdi, rcx
    call bytes_new
    mov r12, rax
    mov r8, [rbp - TRC_PBUF]
    mov rdx, [r8 + PyBytesObject.ob_size]
    test rdx, rdx
    jz .trc_snap_p2
    lea rdi, [r12 + PyBytesObject.data]
    lea rsi, [r8 + PyBytesObject.data]
    call ap_memcpy
.trc_snap_p2:
    mov r8, [rbp - TRC_PBUF]
    mov r9, [rbp - TRC_INOBJ]
    mov rdx, [r9 + PyBytesObject.ob_size]
    test rdx, rdx
    jz .trc_snap_set
    lea rdi, [r12 + PyBytesObject.data]
    add rdi, [r8 + PyBytesObject.ob_size]
    lea rsi, [r9 + PyBytesObject.data]
    call ap_memcpy
.trc_snap_set:
    mov rdi, rbx
    call tw_reset_snapshot
    mov [rbx + PyTextIOWrapperObject.t_snapshot_b], r12
    mov rax, [rbp - TRC_PFLG]
    mov [rbx + PyTextIOWrapperObject.t_snapshot_flg], rax
    or dword [rbx + PyTextIOWrapperObject.t_flags], TW_HAS_SNAPSHOT

.trc_gen_done:
    mov rdi, [rbp - TRC_PBUF]
    test rdi, rdi
    jz .trc_gd_in
    DECREF_V rdi, rcx
.trc_gd_in:
    mov rdi, [rbp - TRC_INOBJ]
    test rdi, rdi
    jz .trc_gd_ret
    call obj_decref
.trc_gd_ret:
    mov eax, 1
    sub eax, [rbp - TRC_EOF]
    pop r12
    pop rbx
    leave
    ret

.trc_bad_buf_rd:
    ; Replace BufferError/TypeError with CPython's TypeError message
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .trc_bbr_set
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.trc_bbr_set:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel tw_msg_bad_buf_rd]
    call set_exception
    jmp .trc_fail
.trc_bad_dec_ret:
    mov rdi, r12
    DECREF_V rdi, rcx
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel tw_msg_bad_dec_ret]
    call set_exception
.trc_fail:
    mov rdi, [rbp - TRC_RAW]
    test rdi, rdi
    jz .trc_f_pbuf
    call ap_free
.trc_f_pbuf:
    mov rdi, [rbp - TRC_PBUF]
    test rdi, rdi
    jz .trc_f_in
    DECREF_V rdi, rcx
.trc_f_in:
    mov rdi, [rbp - TRC_INOBJ]
    test rdi, rdi
    jz .trc_f_ret
    DECREF_V rdi, rcx
.trc_f_ret:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC tw_read_chunk

;; ============================================================================
;; tw_readline_core(rdi = self, rsi = limit) -> rax = owned PyStrObject* or 0
;; Fails: 0
;; limit < 0 means unlimited.  Handles all 5 newline modes, UTF-8 codepoints,
;; multi-chunk lines, and trailing '\r' split across chunks in newline='' mode.
;; ============================================================================
TRL_SELF  equ 8
TRL_LIMIT equ 16
TRL_OUT   equ 24                ; growable UTF-8 output buffer (multi-chunk)
TRL_CAP   equ 32
TRL_BYTES equ 40
TRL_CHARS equ 48
TRL_PEND_CR equ 56              ; 1 if previous chunk ended on '\r' in TW_NL_EMPTY/CRLF
TRL_FRAME equ 64                ; + 4 pushes = 96, 16-aligned
DEF_FUNC tw_readline_core, TRL_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov [rbp - TRL_SELF], rdi
    mov [rbp - TRL_LIMIT], rsi
    mov qword [rbp - TRL_OUT], 0
    mov qword [rbp - TRL_CAP], 0
    mov qword [rbp - TRL_BYTES], 0
    mov qword [rbp - TRL_CHARS], 0
    mov qword [rbp - TRL_PEND_CR], 0

    ; --- ULTRA-FAST IN-BUFFER PATH ---
    ; Conditions:
    ;   - t_pending_len == 0 (no pending writes to flush)
    ;   - t_dec_str != 0 and t_dec_bpos < ob_size
    ;   - limit < 0 (e.g. for line in f: / readline())
    ;   - t_nl_mode == TW_NL_NONE or TW_NL_LF (splits strictly on '\n')
    ;   - t_dec_str is pure ASCII (ob_size == ob_length)
    cmp qword [rbx + PyTextIOWrapperObject.t_pending_len], 0
    jne .trl_general
    test rsi, rsi
    jns .trl_general
    mov eax, [rbx + PyTextIOWrapperObject.t_nl_mode]
    test eax, eax               ; TW_NL_NONE
    jz .trl_uf_nl_ok
    cmp eax, TW_NL_LF
    jne .trl_general
.trl_uf_nl_ok:
    mov r12, [rbx + PyTextIOWrapperObject.t_dec_str]
    test r12, r12
    jz .trl_general
    mov r13, [r12 + PyStrObject.ob_size]
    cmp r13, [r12 + PyStrObject.ob_length]
    jne .trl_general            ; non-ASCII -> general
    mov r14, [rbx + PyTextIOWrapperObject.t_dec_bpos]
    cmp r14, r13
    jge .trl_general            ; buffer exhausted -> refill

    lea rdi, [r12 + PyStrObject.data]
    mov rsi, r14
    mov rdx, r13
    mov ecx, 10
    call tw_scan_byte
    cmp rax, -1
    je .trl_general             ; spans chunk boundary -> general

    ; Hit '\n' at rax! Slice [r14 .. rax+1) in one allocation!
    lea r13, [rax + 1]
    mov [rbx + PyTextIOWrapperObject.t_dec_bpos], r13
    mov [rbx + PyTextIOWrapperObject.t_dec_pos], r13
    sub r13, r14                ; line length (bytes == chars)
    mov rdi, r13
    mov rsi, r13
    call str_alloc_bytes
    mov rbx, rax
    lea rdi, [rbx + PyStrObject.data]
    lea rsi, [r12 + PyStrObject.data]
    add rsi, r14
    mov rdx, r13
    call ap_memcpy
    mov rax, rbx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.trl_general:
    ; Flush any pending writes first
    mov rdi, rbx
    call tw_writeflush
    ERR_M1 .trl_fail

    cmp qword [rbp - TRL_LIMIT], 0
    je .trl_empty

.trl_loop:
    ; Ensure t_dec_str has unconsumed bytes
    mov r12, [rbx + PyTextIOWrapperObject.t_dec_str]
    test r12, r12
    jz .trl_refill
    mov r14, [rbx + PyTextIOWrapperObject.t_dec_bpos]
    cmp r14, [r12 + PyStrObject.ob_size]
    jl .trl_have_chunk

.trl_refill:
    mov rdi, rbx
    call tw_read_chunk
    ERR_M1 .trl_fail
    test eax, eax
    jz .trl_eof_chk
    ; Skip empty decoded chunks (e.g. decoder buffered incomplete sequence)
    mov r12, [rbx + PyTextIOWrapperObject.t_dec_str]
    test r12, r12
    jz .trl_refill
    cmp qword [r12 + PyStrObject.ob_size], 0
    je .trl_refill
    xor r14d, r14d
    jmp .trl_have_chunk

.trl_eof_chk:
    ; EOF reached: final decode may still have produced trailing chars in t_dec_str!
    mov r12, [rbx + PyTextIOWrapperObject.t_dec_str]
    test r12, r12
    jz .trl_eof_finish
    mov r14, [rbx + PyTextIOWrapperObject.t_dec_bpos]
    cmp r14, [r12 + PyStrObject.ob_size]
    jl .trl_have_chunk
.trl_eof_finish:
    ; If nothing in buffer, clear snapshot on EOF (matching lib/_io.py line 1972)
    cmp qword [rbp - TRL_BYTES], 0
    jne .trl_emit_out
    mov rdi, rbx
    call tw_reset_decoded
    mov rdi, rbx
    call tw_reset_snapshot
    jmp .trl_empty

.trl_have_chunk:
    ; r12 = t_dec_str, r14 = start byte offset in r12
    ; Check if previous chunk ended with '\r' in TW_NL_EMPTY or TW_NL_CRLF!
    cmp qword [rbp - TRL_PEND_CR], 0
    je .trl_chunk_scan
    mov qword [rbp - TRL_PEND_CR], 0
    cmp byte [r12 + PyStrObject.data + r14], 10
    jne .trl_pend_cr_no_lf
    ; Next char is '\n' -> consume this 1 byte ('\n') and FINISH the line!
    ; (Also check limit!)
    mov rax, [rbp - TRL_LIMIT]
    test rax, rax
    js .trl_take_one_lf
    cmp [rbp - TRL_CHARS], rax
    jge .trl_emit_out
.trl_take_one_lf:
    lea r13, [r14 + 1]
    mov [rbx + PyTextIOWrapperObject.t_dec_bpos], r13
    inc qword [rbx + PyTextIOWrapperObject.t_dec_pos]
    lea rsi, [r12 + PyStrObject.data + r14]
    mov edx, 1
    mov ecx, 1
    jmp .trl_append_and_finish
.trl_pend_cr_no_lf:
    ; In TW_NL_EMPTY, the '\r' itself ended the line! In TW_NL_CRLF, keep scanning!
    cmp dword [rbx + PyTextIOWrapperObject.t_nl_mode], TW_NL_EMPTY
    je .trl_emit_out

.trl_chunk_scan:
    ; Compute search end byte r13 = min(ob_size, limit_byte_end)
    mov r13, [r12 + PyStrObject.ob_size]
    mov rax, [rbp - TRL_LIMIT]
    test rax, rax
    js .trl_scan_mode
    sub rax, [rbp - TRL_CHARS]  ; remaining cp allowed
    jle .trl_emit_out
    ; If r12 is ASCII, remaining bytes == remaining cp
    mov rcx, [r12 + PyStrObject.ob_size]
    cmp rcx, [r12 + PyStrObject.ob_length]
    jne .trl_lim_utf8
    lea r8, [r14 + rax]
    cmp r8, r13
    cmovl r13, r8
    jmp .trl_scan_mode
.trl_lim_utf8:
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, r13
    mov rdx, r14
    mov rcx, rax
    call tw_utf8_advance_cp
    mov r13, rax

.trl_scan_mode:
    ; Search r12.data[r14 .. r13) according to t_nl_mode
    ; Result: r8 = stop_byte, r9d = found_eol (1 = done, 0 = continue to next chunk)
    mov eax, [rbx + PyTextIOWrapperObject.t_nl_mode]
    cmp eax, TW_NL_NONE
    je .trl_m_lf
    cmp eax, TW_NL_LF
    je .trl_m_lf
    cmp eax, TW_NL_CR
    je .trl_m_cr
    cmp eax, TW_NL_EMPTY
    je .trl_m_empty
    ; else TW_NL_CRLF

.trl_m_crlf:
    mov r8, r14
.trl_crlf_lp:
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, r8
    mov rdx, r13
    mov ecx, 13
    call tw_scan_byte
    cmp rax, -1
    je .trl_no_eol
    lea rcx, [rax + 1]
    cmp rcx, r13
    jge .trl_crlf_at_end
    cmp byte [r12 + PyStrObject.data + rcx], 10
    je .trl_crlf_hit
    mov r8, rcx
    jmp .trl_crlf_lp
.trl_crlf_at_end:
    ; '\r' at very end of search window: if at end of chunk (not limit), set PEND_CR!
    cmp r13, [r12 + PyStrObject.ob_size]
    jne .trl_no_eol
    mov qword [rbp - TRL_PEND_CR], 1
    jmp .trl_no_eol
.trl_crlf_hit:
    lea r8, [rax + 2]
    mov r9d, 1
    jmp .trl_commit_slice

.trl_m_cr:
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, r14
    mov rdx, r13
    mov ecx, 13
    call tw_scan_byte
    cmp rax, -1
    je .trl_no_eol
    lea r8, [rax + 1]
    mov r9d, 1
    jmp .trl_commit_slice

.trl_m_empty:
    ; Universal untranslated: earliest of '\n' and '\r'
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, r14
    mov rdx, r13
    mov ecx, 10
    call tw_scan_byte
    push rax                    ; save i_n
    sub rsp, 8
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, r14
    mov rdx, r13
    mov ecx, 13
    call tw_scan_byte           ; rax = i_r
    add rsp, 8
    pop rcx                     ; rcx = i_n
    cmp rax, -1
    je .trl_emp_only_n
    cmp rcx, -1
    je .trl_emp_r_wins
    cmp rax, rcx
    jl .trl_emp_r_wins
.trl_emp_only_n:
    cmp rcx, -1
    je .trl_no_eol
    lea r8, [rcx + 1]
    mov r9d, 1
    jmp .trl_commit_slice
.trl_emp_r_wins:
    lea rdx, [rax + 1]
    cmp rdx, r13
    jge .trl_emp_r_at_end
    cmp byte [r12 + PyStrObject.data + rdx], 10
    jne .trl_emp_r_1
    lea r8, [rax + 2]
    mov r9d, 1
    jmp .trl_commit_slice
.trl_emp_r_at_end:
    ; '\r' at end of chunk: if not stopped by limit, wait for next chunk to check '\n'!
    cmp r13, [r12 + PyStrObject.ob_size]
    jne .trl_emp_r_1
    mov qword [rbp - TRL_PEND_CR], 1
    jmp .trl_no_eol
.trl_emp_r_1:
    mov r8, rdx
    mov r9d, 1
    jmp .trl_commit_slice

.trl_m_lf:
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, r14
    mov rdx, r13
    mov ecx, 10
    call tw_scan_byte
    cmp rax, -1
    je .trl_no_eol
    lea r8, [rax + 1]
    mov r9d, 1
    jmp .trl_commit_slice

.trl_no_eol:
    mov r8, r13
    xor r9d, r9d

.trl_commit_slice:
    ; Consume [r14 .. r8) from r12; r9d = found_eol
    mov rdx, r8
    sub rdx, r14                ; rdx = slice_bytes
    ; Compute slice_chars in rcx
    mov rax, [r12 + PyStrObject.ob_size]
    cmp rax, [r12 + PyStrObject.ob_length]
    je .trl_cs_ascii
    push r8
    push r9
    lea rdi, [r12 + PyStrObject.data + r14]
    mov rsi, rdx
    call tw_utf8_count_cp
    pop r9
    pop r8
    mov rcx, rax
    mov rdx, r8
    sub rdx, r14
    jmp .trl_cs_adv
.trl_cs_ascii:
    mov rcx, rdx
.trl_cs_adv:
    mov [rbx + PyTextIOWrapperObject.t_dec_bpos], r8
    add [rbx + PyTextIOWrapperObject.t_dec_pos], rcx

    ; Single-chunk fast return if TRL_BYTES == 0 and (found_eol or hit limit)
    cmp qword [rbp - TRL_BYTES], 0
    jne .trl_append_chunk
    test r9d, r9d
    jnz .trl_direct_return
    mov rax, [rbp - TRL_LIMIT]
    test rax, rax
    js .trl_append_chunk
    cmp rcx, rax
    jl .trl_append_chunk

.trl_direct_return:
    ; Return [r14 .. r8) directly as a new PyStrObject*
    push rdx
    sub rsp, 8
    mov rdi, rdx
    mov rsi, rcx
    call str_alloc_bytes
    mov r13, rax
    add rsp, 8
    pop rdx
    lea rdi, [r13 + PyStrObject.data]
    lea rsi, [r12 + PyStrObject.data + r14]
    call ap_memcpy
    mov rax, r13
    jmp .trl_done_free

.trl_append_chunk:
    ; Append r12.data[r14 .. r14+rdx) (rcx chars) to TRL_OUT
    lea rsi, [r12 + PyStrObject.data + r14]
    push r9
    sub rsp, 8
    call .trl_grow_append
    add rsp, 8
    pop r9
    test r9d, r9d
    jnz .trl_emit_out
    mov rax, [rbp - TRL_LIMIT]
    test rax, rax
    js .trl_loop
    cmp [rbp - TRL_CHARS], rax
    jl .trl_loop
    jmp .trl_emit_out

.trl_append_and_finish:
    call .trl_grow_append
    jmp .trl_emit_out

.trl_grow_append:
    ; Internal local subroutine: rsi=src, rdx=nbytes, rcx=nchars
    push rdx
    push rcx
    push rsi
    mov rax, [rbp - TRL_BYTES]
    add rax, rdx
    cmp rax, [rbp - TRL_CAP]
    jle .tga_copy
    mov r8, [rbp - TRL_CAP]
    test r8, r8
    jnz .tga_dbl
    mov r8d, 256
.tga_dbl:
    cmp r8, rax
    jge .tga_realloc
    add r8, r8
    jmp .tga_dbl
.tga_realloc:
    mov [rbp - TRL_CAP], r8
    mov rdi, [rbp - TRL_OUT]
    mov rsi, r8
    call ap_realloc
    mov [rbp - TRL_OUT], rax
.tga_copy:
    pop rsi
    pop rcx
    pop rdx
    mov rdi, [rbp - TRL_OUT]
    add rdi, [rbp - TRL_BYTES]
    add [rbp - TRL_BYTES], rdx
    add [rbp - TRL_CHARS], rcx
    call ap_memcpy
    ret

.trl_emit_out:
    mov rdi, [rbp - TRL_BYTES]
    test rdi, rdi
    jz .trl_empty
    mov rsi, [rbp - TRL_CHARS]
    call str_alloc_bytes
    mov r13, rax
    lea rdi, [r13 + PyStrObject.data]
    mov rsi, [rbp - TRL_OUT]
    mov rdx, [rbp - TRL_BYTES]
    call ap_memcpy
    mov rax, r13
    jmp .trl_done_free

.trl_empty:
    xor edi, edi
    xor esi, esi
    call str_alloc_bytes
.trl_done_free:
    mov r12, rax
    mov rdi, [rbp - TRL_OUT]
    test rdi, rdi
    jz .trl_ret_r12
    call ap_free
.trl_ret_r12:
    mov rax, r12
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.trl_fail:
    mov rdi, [rbp - TRL_OUT]
    test rdi, rdi
    jz .trl_fail_ret
    call ap_free
.trl_fail_ret:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tw_readline_core

;; ============================================================================
;; tw_read_core(rdi = self, rsi = size) -> rax = owned PyStrObject* or 0
;; Fails: 0
;; size < 0 reads to EOF.
;; ============================================================================
TRD_SELF  equ 8
TRD_SIZE  equ 16
TRD_OUT   equ 24
TRD_CAP   equ 32
TRD_BYTES equ 40
TRD_CHARS equ 48
TRD_FRAME equ 56                ; + 3 pushes = 80, 16-aligned
DEF_FUNC tw_read_core, TRD_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - TRD_SELF], rdi
    mov [rbp - TRD_SIZE], rsi
    mov qword [rbp - TRD_OUT], 0
    mov qword [rbp - TRD_CAP], 0
    mov qword [rbp - TRD_BYTES], 0
    mov qword [rbp - TRD_CHARS], 0

    mov rdi, rbx
    call tw_check_detached
    ERR_NULL .trd_fail
    mov rdi, rbx
    call tw_buffer_is_closed
    ERR_M1 .trd_fail
    test eax, eax
    jnz .trd_closed

    ; Check buffer readable
    mov rdi, rbx
    call tw_is_fast_buf
    test eax, eax
    jz .trd_chk_rd_slow
    mov rcx, [rbx + PyTextIOWrapperObject.t_buffer]
    test dword [rcx + PyBufferedObject.b_flags], BUF_READABLE
    jz .trd_not_readable
    jmp .trd_rd_ok
.trd_chk_rd_slow:
    mov rdi, [rbx + PyTextIOWrapperObject.t_buffer]
    lea rsi, [rel tw_n_readable]
    call buf_call_method_0
    ERR_NULL .trd_fail
    mov r12, rax
    mov rdi, r12
    call obj_is_true            ; err: -1 checked after decref
    mov r13, rax
    mov rdi, r12
    DECREF_V rdi, rcx
    cmp r13, -1
    je .trd_fail
    test r13, r13
    jz .trd_not_readable

.trd_rd_ok:
    mov rdi, rbx
    call tw_writeflush
    ERR_M1 .trd_fail

    cmp qword [rbp - TRD_SIZE], 0
    je .trd_empty

    ; Loop draining t_dec_str and refilling via tw_read_chunk until size or EOF
.trd_loop:
    mov r12, [rbx + PyTextIOWrapperObject.t_dec_str]
    test r12, r12
    jz .trd_refill
    mov r8, [rbx + PyTextIOWrapperObject.t_dec_bpos]
    mov r9, [r12 + PyStrObject.ob_size]
    cmp r8, r9
    jge .trd_refill

    ; Available chars in r12 = ob_length - t_dec_pos
    mov rcx, [r12 + PyStrObject.ob_length]
    sub rcx, [rbx + PyTextIOWrapperObject.t_dec_pos]
    mov rax, [rbp - TRD_SIZE]
    test rax, rax
    js .trd_take_whole_chunk
    sub rax, [rbp - TRD_CHARS]  ; remaining wanted
    jle .trd_emit
    cmp rax, rcx
    jge .trd_take_whole_chunk

    ; Take partial chunk: rax chars starting at byte r8
    mov rcx, rax
    cmp r9, [r12 + PyStrObject.ob_length]
    je .trd_part_ascii
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, r9
    mov rdx, r8
    ; rcx = wanted cp
    call tw_utf8_advance_cp     ; rax = end_b, rdx = cp
    mov r13, rax
    sub r13, [rbx + PyTextIOWrapperObject.t_dec_bpos] ; r13 = take_bytes
    mov rcx, rdx                ; rcx = take_chars
    jmp .trd_commit_take
.trd_part_ascii:
    mov r13, rcx                ; take_bytes == take_chars
    jmp .trd_commit_take

.trd_take_whole_chunk:
    mov r13, r9
    sub r13, r8                 ; take_bytes
    ; rcx = take_chars

.trd_commit_take:
    mov r8, [rbx + PyTextIOWrapperObject.t_dec_bpos]
    add [rbx + PyTextIOWrapperObject.t_dec_bpos], r13
    add [rbx + PyTextIOWrapperObject.t_dec_pos], rcx

    ; Fast return if nothing accumulated yet and bounded read is now complete!
    cmp qword [rbp - TRD_BYTES], 0
    jne .trd_append
    mov rax, [rbp - TRD_SIZE]
    test rax, rax
    js .trd_append
    cmp rcx, rax
    jl .trd_append
    ; Slice directly into new PyStrObject*
    push r8
    sub rsp, 8
    mov rdi, r13
    mov rsi, rcx
    call str_alloc_bytes
    mov r12, rax
    add rsp, 8
    pop r8
    lea rdi, [r12 + PyStrObject.data]
    mov rax, [rbx + PyTextIOWrapperObject.t_dec_str]
    lea rsi, [rax + PyStrObject.data + r8]
    mov rdx, r13
    call ap_memcpy
    mov rax, r12
    jmp .trd_done_free

.trd_append:
    ; Grow TRD_OUT and copy r13 bytes
    mov rax, [rbp - TRD_BYTES]
    add rax, r13
    cmp rax, [rbp - TRD_CAP]
    jle .trd_app_copy
    mov r9, [rbp - TRD_CAP]
    test r9, r9
    jnz .trd_app_dbl
    mov r9d, 4096
.trd_app_dbl:
    cmp r9, rax
    jge .trd_app_realloc
    add r9, r9
    jmp .trd_app_dbl
.trd_app_realloc:
    mov [rbp - TRD_CAP], r9
    push r8
    push rcx
    mov rdi, [rbp - TRD_OUT]
    mov rsi, r9
    call ap_realloc
    pop rcx
    pop r8
    mov [rbp - TRD_OUT], rax
.trd_app_copy:
    mov rdi, [rbp - TRD_OUT]
    add rdi, [rbp - TRD_BYTES]
    add [rbp - TRD_BYTES], r13
    add [rbp - TRD_CHARS], rcx
    lea rsi, [r12 + PyStrObject.data + r8]
    mov rdx, r13
    call ap_memcpy

    mov rax, [rbp - TRD_SIZE]
    test rax, rax
    js .trd_loop
    cmp [rbp - TRD_CHARS], rax
    jl .trd_loop
    jmp .trd_emit

.trd_refill:
    mov rdi, rbx
    call tw_read_chunk
    ERR_M1 .trd_fail
    test eax, eax
    jnz .trd_loop
    ; EOF: drain any final decoded bytes in t_dec_str (respecting TRD_SIZE), then stop!
    mov r12, [rbx + PyTextIOWrapperObject.t_dec_str]
    test r12, r12
    jz .trd_eof_done
    mov r8, [rbx + PyTextIOWrapperObject.t_dec_bpos]
    mov r9, [r12 + PyStrObject.ob_size]
    cmp r8, r9
    jge .trd_eof_done
    mov rcx, [r12 + PyStrObject.ob_length]
    sub rcx, [rbx + PyTextIOWrapperObject.t_dec_pos]
    mov rax, [rbp - TRD_SIZE]
    test rax, rax
    js .trd_eof_whole
    sub rax, [rbp - TRD_CHARS]
    jle .trd_eof_done
    cmp rax, rcx
    jge .trd_eof_whole
    ; Partial take on final chunk: take rax chars starting at r8
    mov rcx, rax
    cmp r9, [r12 + PyStrObject.ob_length]
    je .trd_eof_part_ascii
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, r9
    mov rdx, r8
    call tw_utf8_advance_cp
    mov r13, rax
    sub r13, [rbx + PyTextIOWrapperObject.t_dec_bpos]
    mov rcx, rdx
    jmp .trd_eof_commit
.trd_eof_part_ascii:
    mov r13, rcx
    jmp .trd_eof_commit
.trd_eof_whole:
    mov r13, r9
    sub r13, r8
.trd_eof_commit:
    mov r8, [rbx + PyTextIOWrapperObject.t_dec_bpos]
    add [rbx + PyTextIOWrapperObject.t_dec_bpos], r13
    add [rbx + PyTextIOWrapperObject.t_dec_pos], rcx
    ; Append final piece
    mov rax, [rbp - TRD_BYTES]
    add rax, r13
    cmp rax, [rbp - TRD_CAP]
    jle .trd_eof_copy
    mov [rbp - TRD_CAP], rax
    push r8
    push rcx
    mov rdi, [rbp - TRD_OUT]
    mov rsi, rax
    call ap_realloc
    pop rcx
    pop r8
    mov [rbp - TRD_OUT], rax
.trd_eof_copy:
    mov rdi, [rbp - TRD_OUT]
    add rdi, [rbp - TRD_BYTES]
    add [rbp - TRD_BYTES], r13
    add [rbp - TRD_CHARS], rcx
    lea rsi, [r12 + PyStrObject.data + r8]
    mov rdx, r13
    call ap_memcpy
.trd_eof_done:
    cmp qword [rbp - TRD_SIZE], 0
    jge .trd_emit
    ; read() to EOF resets decoded and snapshot (matching CPython)
    mov rdi, rbx
    call tw_reset_decoded
    mov rdi, rbx
    call tw_reset_snapshot

.trd_emit:
    mov rdi, [rbp - TRD_BYTES]
    test rdi, rdi
    jz .trd_empty
    mov rsi, [rbp - TRD_CHARS]
    call str_alloc_bytes
    mov r12, rax
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, [rbp - TRD_OUT]
    mov rdx, [rbp - TRD_BYTES]
    call ap_memcpy
    mov rax, r12
    jmp .trd_done_free

.trd_empty:
    xor edi, edi
    xor esi, esi
    call str_alloc_bytes
.trd_done_free:
    mov r12, rax
    mov rdi, [rbp - TRD_OUT]
    test rdi, rdi
    jz .trd_ret_r12
    call ap_free
.trd_ret_r12:
    mov rax, r12
    pop r13
    pop r12
    pop rbx
    leave
    ret
.trd_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel tw_msg_closed]
    call set_exception
    jmp .trd_fail
.trd_not_readable:
    mov rdi, [rel io_unsupported_type]
    lea rsi, [rel tw_msg_not_readable]
    call set_exception
.trd_fail:
    mov rdi, [rbp - TRD_OUT]
    test rdi, rdi
    jz .trd_fail_ret
    call ap_free
.trd_fail_ret:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tw_read_core
