; json.asm - native `_json` module (`scanstring`, `make_scanner` / `_json.Scanner`,
; and `json_module_create`).
;
; Pairs with `src/modules/json_encode.asm` (`encode_basestring`,
; `encode_basestring_ascii`, `make_encoder` / `_json.Encoder`) to provide the
; complete native CPython `_json` C-accelerator module in x86-64 assembly.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"

ASM_INIT

extern ap_free
extern ap_malloc
extern ap_memcpy
extern ap_realloc
extern bool_false
extern bool_true
extern builtin_func_new_checked
extern dict_get
extern dict_new
extern dict_set
extern dict_set_str
extern exc_AttributeError_type
extern exc_RecursionError_type
extern exc_StopIteration_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_install
extern exc_new
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern getset_descr_new
extern instance_getattr
extern instance_setattr
extern int_from_i64
extern json_encode_basestring_ascii_fn
extern json_encode_basestring_fn
extern json_encoder_init_type
extern json_encoder_type
extern list_append
extern list_new
extern module_new
extern none_singleton
extern obj_as_index
extern obj_call_n
extern obj_decref
extern obj_getattr_opt
extern obj_is_true
extern recursion_limit
extern set_exception
extern str_byte_to_cp
extern str_cp_offset
extern str_from_cstr_heap
extern str_new_heap
extern sys_modules_dict
extern tuple_new
extern type_stamp_methods
extern type_type

; PyJsonScannerObject (80 bytes, GC-tracked)
struc PyJsonScannerObject
    .ob_ref_local:      resd 1  ; +0
    .ob_ref_shared:     resd 1  ; +4
    .ob_tid:            resd 1  ; +8
    .ob_mutex:          resd 1  ; +12
    .ob_type:           resq 1  ; +16
    .js_strict:         resq 1  ; +24  0 or 1
    .js_object_hook:    resq 1  ; +32  Value (owned)
    .js_pairs_hook:     resq 1  ; +40  Value (owned)
    .js_parse_float:    resq 1  ; +48  Value (owned)
    .js_parse_int:      resq 1  ; +56  Value (owned)
    .js_parse_constant: resq 1  ; +64  Value (owned)
    .js_memo:           resq 1  ; +72  PyDictObject* (owned, key interning)
endstruc

; Dynamic byte buffer for scanstring decoding (24 bytes on stack)
struc ScanBuf
    .data:  resq 1
    .len:   resq 1
    .cap:   resq 1
endstruc

section .text

;; ============================================================================
;; js_is_str(rdi = Value) -> eax = 1 if str/subclass, 0 otherwise
;; ============================================================================
DEF_FUNC_BARE js_is_str
    V_TEST_PTR rdi, rax
    ja .no
    test rdi, rdi
    jz .no
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    setnz al
    movzx eax, al
    ret
.no:
    xor eax, eax
    ret
END_FUNC js_is_str

;; ============================================================================
;; js_raise_errmsg(rdi = msg cstr, rsi = doc PyStrObject*, rdx = char_pos i64)
;;   -> void (installs json.decoder.JSONDecodeError(msg, doc, pos), or ValueError)
;; ============================================================================
JRE_MSG   equ 8
JRE_DOC   equ 16
JRE_POS   equ 24
JRE_CLS   equ 32
JRE_STR   equ 40
JRE_A2    equ 48                        ; pos int (args[2])
JRE_A1    equ 56                        ; doc str (args[1])
JRE_A0    equ 64                        ; msg str (args[0], lowest addr)
JRE_FRAME equ 64                        ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL js_raise_errmsg, JRE_FRAME
    mov [rbp - JRE_MSG], rdi
    mov [rbp - JRE_DOC], rsi
    mov [rbp - JRE_POS], rdx

    ; Look up sys.modules["json.decoder"].JSONDecodeError
    lea rdi, [rel js_s_json_decoder]
    call str_from_cstr_heap
    mov [rbp - JRE_STR], rax
    mov rdi, [rel sys_modules_dict]
    mov rsi, rax
    call dict_get                       ; err: fallback to ValueError on lookup failure
    push rax
    sub rsp, 8
    mov rdi, [rbp - JRE_STR]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .fallback
    mov [rbp - JRE_CLS], rax            ; temporarily holds module

    lea rdi, [rel js_s_JSONDecodeError]
    call str_from_cstr_heap
    mov [rbp - JRE_STR], rax
    mov rdi, [rbp - JRE_CLS]
    mov rsi, rax
    call obj_getattr_opt
    push rax
    sub rsp, 8
    mov rdi, [rbp - JRE_STR]
    call obj_decref
    mov rax, [rbp - JRE_CLS]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .fallback
    mov [rbp - JRE_CLS], rax

    ; Construct JSONDecodeError(msg, doc, pos)
    mov rdi, [rbp - JRE_MSG]
    call str_from_cstr_heap
    mov [rbp - JRE_A0], rax
    mov rax, [rbp - JRE_DOC]
    mov [rbp - JRE_A1], rax
    mov rdi, [rbp - JRE_POS]
    call int_from_i64
    V_PACK rax, rdx
    mov [rbp - JRE_A2], rax

    mov rdi, [rbp - JRE_CLS]
    lea rsi, [rbp - JRE_A0]
    mov edx, 3
    call obj_call_n                     ; err: checked via test rax, rax below
    push rax
    sub rsp, 8
    mov rdi, [rbp - JRE_A0]
    call obj_decref
    mov rax, [rbp - JRE_A2]
    DECREF_V rax, rcx
    mov rax, [rbp - JRE_CLS]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .done                            ; JSONDecodeError() itself raised
    mov rdi, rax
    call exc_install
    leave
    ret

.fallback:
    lea rdi, [rel exc_ValueError_type]
    mov rsi, [rbp - JRE_MSG]
    call set_exception
.done:
    leave
    ret
END_FUNC js_raise_errmsg

;; ============================================================================
;; js_raise_stop_iter(rdi = char_pos i64) -> void
;; Installs StopIteration(char_pos) for top-level scanner mismatch.
;; ============================================================================
JSI_VAL   equ 8
JSI_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL js_raise_stop_iter, JSI_FRAME
    call int_from_i64
    V_PACK rax, rdx
    mov [rbp - JSI_VAL], rax
    lea rdi, [rel exc_StopIteration_type]
    mov rsi, rax
    call exc_new
    push rax
    sub rsp, 8
    mov rax, [rbp - JSI_VAL]
    DECREF_V rax, rcx
    add rsp, 8
    pop rdi
    call exc_install
    leave
    ret
END_FUNC js_raise_stop_iter

;; sbuf_init(rdi = ScanBuf*, rsi = initial_cap) -> int (0 ok, -1 oom)
SBI_BUF   equ 8
SBI_CAP   equ 16
SBI_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL sbuf_init, SBI_FRAME
    mov [rbp - SBI_BUF], rdi
    cmp rsi, 64
    jae .ok
    mov esi, 64
.ok:
    mov [rbp - SBI_CAP], rsi
    mov rdi, rsi
    call ap_malloc
    test rax, rax
    jz .oom
    mov rcx, [rbp - SBI_BUF]
    mov [rcx + ScanBuf.data], rax
    mov qword [rcx + ScanBuf.len], 0
    mov rdx, [rbp - SBI_CAP]
    mov [rcx + ScanBuf.cap], rdx
    xor eax, eax
    leave
    ret
.oom:
    mov rax, -1
    leave
    ret
END_FUNC sbuf_init

;; sbuf_ensure(rdi = ScanBuf*, rsi = extra) -> int (0 ok, -1 oom)
SBE_BUF   equ 8
SBE_CAP   equ 16
SBE_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL sbuf_ensure, SBE_FRAME
    mov rax, [rdi + ScanBuf.len]
    add rax, rsi
    cmp rax, [rdi + ScanBuf.cap]
    jbe .ok
    mov [rbp - SBE_BUF], rdi
    mov rcx, [rdi + ScanBuf.cap]
.grow:
    shl rcx, 1
    cmp rcx, rax
    jb .grow
    mov [rbp - SBE_CAP], rcx
    mov rdi, [rdi + ScanBuf.data]
    mov rsi, rcx
    call ap_realloc
    test rax, rax
    jz .oom
    mov rcx, [rbp - SBE_BUF]
    mov [rcx + ScanBuf.data], rax
    mov rdx, [rbp - SBE_CAP]
    mov [rcx + ScanBuf.cap], rdx
.ok:
    xor eax, eax
    leave
    ret
.oom:
    mov rax, -1
    leave
    ret
END_FUNC sbuf_ensure

;; sbuf_append_utf8(rdi = ScanBuf*, esi = Unicode code point 0..0x10FFFF) -> int
SBU_BUF   equ 8
SBU_CP    equ 16
SBU_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL sbuf_append_utf8, SBU_FRAME
    mov [rbp - SBU_BUF], rdi
    mov [rbp - SBU_CP], rsi
    mov esi, 4
    call sbuf_ensure
    test rax, rax
    js .fail
    mov rcx, [rbp - SBU_BUF]
    mov rdi, [rcx + ScanBuf.data]
    add rdi, [rcx + ScanBuf.len]
    mov eax, [rbp - SBU_CP]
    cmp eax, 0x80
    jb .u1
    cmp eax, 0x800
    jb .u2
    cmp eax, 0x10000
    jb .u3
    ; 4 bytes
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
    add qword [rcx + ScanBuf.len], 4
    jmp .ok
.u1:
    mov [rdi], al
    inc qword [rcx + ScanBuf.len]
    jmp .ok
.u2:
    mov edx, eax
    shr edx, 6
    or edx, 0xC0
    mov [rdi], dl
    and eax, 0x3F
    or eax, 0x80
    mov [rdi + 1], al
    add qword [rcx + ScanBuf.len], 2
    jmp .ok
.u3:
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
    add qword [rcx + ScanBuf.len], 3
.ok:
    xor eax, eax
    leave
    ret
.fail:
    mov rax, -1
    leave
    ret
END_FUNC sbuf_append_utf8

;; js_parse_hex4(rdi = char* ptr) -> eax = 0..0xFFFF, or -1 if invalid hex
DEF_FUNC_BARE js_parse_hex4
    xor eax, eax
    xor ecx, ecx
.loop:
    movzx edx, byte [rdi + rcx]
    cmp edx, '0'
    jb .bad
    cmp edx, '9'
    jbe .dig
    cmp edx, 'A'
    jb .bad
    cmp edx, 'F'
    jbe .up
    cmp edx, 'a'
    jb .bad
    cmp edx, 'f'
    ja .bad
    sub edx, 'a' - 10
    jmp .acc
.up:
    sub edx, 'A' - 10
    jmp .acc
.dig:
    sub edx, '0'
.acc:
    shl eax, 4
    or eax, edx
    inc ecx
    cmp ecx, 4
    jb .loop
    ret
.bad:
    mov eax, -1
    ret
END_FUNC js_parse_hex4

;; ============================================================================
;; js_scanstring_raw(rdi = doc PyStrObject*, rsi = start_byte_off,
;;                   edx = strict (0/1), rcx = next_byte_out int64*)
;;   -> rax = owned PyStrObject* or 0 (JSONDecodeError installed)
;; Scans a JSON string starting at byte offset `start_byte_off` (right AFTER
;; the opening '"'). Writes byte offset right AFTER closing '"' to *next_byte_out.
;; Fails: 0
;; ============================================================================
SSR_DOC    equ 8
SSR_BEGIN  equ 16                       ; byte offset of opening '"' (start - 1)
SSR_STRICT equ 24
SSR_OUT    equ 32
SSR_BASE   equ 40                       ; &doc->data[0]
SSR_END    equ 48                       ; &doc->data[ob_size]
SSR_RUN    equ 56                       ; start of current literal run
SSR_HI     equ 64                       ; high surrogate temp
SSR_BUF    equ 88                       ; 24-byte ScanBuf at [rbp-88..rbp-65]
SSR_FRAME  equ 96                       ; + 2 pushes = 112, 16-aligned
DEF_FUNC_LOCAL js_scanstring_raw, SSR_FRAME
    push rbx
    push r12
    mov [rbp - SSR_DOC], rdi
    lea rax, [rsi - 1]
    mov [rbp - SSR_BEGIN], rax
    mov [rbp - SSR_STRICT], rdx
    mov [rbp - SSR_OUT], rcx

    lea r8, [rdi + PyStrObject.data]
    mov [rbp - SSR_BASE], r8
    mov r12, [rdi + PyStrObject.ob_size]
    add r12, r8
    mov [rbp - SSR_END], r12
    lea rbx, [r8 + rsi]                 ; rbx = current scan ptr

    ; Fast path: scan until '"' or '\' or control char (if strict)
    mov [rbp - SSR_RUN], rbx
.fast_scan:
    cmp rbx, r12
    jae .unterminated_no_buf
    movzx eax, byte [rbx]
    cmp eax, '"'
    je .fast_hit
    cmp eax, '\'
    je .need_buf
    cmp eax, 0x20
    jb .fast_ctrl
    inc rbx
    jmp .fast_scan

.fast_ctrl:
    cmp qword [rbp - SSR_STRICT], 0
    jne .bad_ctrl_no_buf
    inc rbx
    jmp .fast_scan

.fast_hit:
    ; Zero-escape string! Slice directly from doc bytes
    mov rdi, [rbp - SSR_RUN]
    mov rsi, rbx
    sub rsi, rdi
    call str_new_heap
    mov rcx, [rbp - SSR_OUT]
    lea rdx, [rbx + 1]
    sub rdx, [rbp - SSR_BASE]
    mov [rcx], rdx
    pop r12
    pop rbx
    leave
    ret

.need_buf:
    ; Allocate ScanBuf and copy initial literal prefix [SSR_RUN..rbx)
    lea rdi, [rbp - SSR_BUF]
    mov rsi, rbx
    sub rsi, [rbp - SSR_RUN]
    add rsi, 64
    call sbuf_init
    test rax, rax
    js .fail
    mov rdx, rbx
    sub rdx, [rbp - SSR_RUN]
    test rdx, rdx
    jz .handle_escape
    lea rdi, [rbp - SSR_BUF]
    mov rsi, [rbp - SSR_RUN]
    push rdx
    sub rsp, 8
    mov rdi, [rbp - SSR_BUF + ScanBuf.data]
    call ap_memcpy
    add rsp, 8
    pop rdx
    mov [rbp - SSR_BUF + ScanBuf.len], rdx
    jmp .handle_escape

.slow_loop:
    mov [rbp - SSR_RUN], rbx
.slow_scan:
    cmp rbx, r12
    jae .unterminated
    movzx eax, byte [rbx]
    cmp eax, '"'
    je .slow_flush_done
    cmp eax, '\'
    je .slow_flush_esc
    cmp eax, 0x20
    jb .slow_ctrl
    inc rbx
    jmp .slow_scan
.slow_ctrl:
    cmp qword [rbp - SSR_STRICT], 0
    jne .bad_ctrl
    inc rbx
    jmp .slow_scan

.slow_flush_done:
    mov rdx, rbx
    sub rdx, [rbp - SSR_RUN]
    test rdx, rdx
    jz .slow_finish
    lea rdi, [rbp - SSR_BUF]
    mov rsi, rdx
    push rdx
    sub rsp, 8
    call sbuf_ensure
    add rsp, 8
    pop rdx
    test rax, rax
    js .fail_free
    mov rdi, [rbp - SSR_BUF + ScanBuf.data]
    add rdi, [rbp - SSR_BUF + ScanBuf.len]
    mov rsi, [rbp - SSR_RUN]
    push rdx
    sub rsp, 8
    call ap_memcpy
    add rsp, 8
    pop rdx
    add [rbp - SSR_BUF + ScanBuf.len], rdx
.slow_finish:
    mov rdi, [rbp - SSR_BUF + ScanBuf.data]
    mov rsi, [rbp - SSR_BUF + ScanBuf.len]
    call str_new_heap
    push rax
    sub rsp, 8
    mov rdi, [rbp - SSR_BUF + ScanBuf.data]
    call ap_free
    add rsp, 8
    pop rax
    mov rcx, [rbp - SSR_OUT]
    lea rdx, [rbx + 1]
    sub rdx, [rbp - SSR_BASE]
    mov [rcx], rdx
    pop r12
    pop rbx
    leave
    ret

.slow_flush_esc:
    mov rdx, rbx
    sub rdx, [rbp - SSR_RUN]
    test rdx, rdx
    jz .handle_escape
    lea rdi, [rbp - SSR_BUF]
    mov rsi, rdx
    push rdx
    sub rsp, 8
    call sbuf_ensure
    add rsp, 8
    pop rdx
    test rax, rax
    js .fail_free
    mov rdi, [rbp - SSR_BUF + ScanBuf.data]
    add rdi, [rbp - SSR_BUF + ScanBuf.len]
    mov rsi, [rbp - SSR_RUN]
    push rdx
    sub rsp, 8
    call ap_memcpy
    add rsp, 8
    pop rdx
    add [rbp - SSR_BUF + ScanBuf.len], rdx

.handle_escape:
    ; rbx points to '\'
    inc rbx
    cmp rbx, r12
    jae .unterminated
    movzx eax, byte [rbx]
    inc rbx
    cmp eax, '"'
    je .esc_byte
    cmp eax, '\'
    je .esc_byte
    cmp eax, '/'
    je .esc_byte
    cmp eax, 'b'
    je .esc_b
    cmp eax, 'f'
    je .esc_f
    cmp eax, 'n'
    je .esc_n
    cmp eax, 'r'
    je .esc_r
    cmp eax, 't'
    je .esc_t
    cmp eax, 'u'
    je .esc_u
    ; Invalid escape: report char offset of the '\'
    lea rsi, [rbx - 2]
    sub rsi, [rbp - SSR_BASE]
    mov rdi, [rbp - SSR_DOC]
    call str_byte_to_cp
    lea rdi, [rel js_err_bad_esc]
    mov rsi, [rbp - SSR_DOC]
    mov rdx, rax
    call js_raise_errmsg
    jmp .fail_free

.esc_b:
    mov eax, 8
    jmp .esc_byte
.esc_f:
    mov eax, 12
    jmp .esc_byte
.esc_n:
    mov eax, 10
    jmp .esc_byte
.esc_r:
    mov eax, 13
    jmp .esc_byte
.esc_t:
    mov eax, 9
.esc_byte:
    push rax
    sub rsp, 8
    lea rdi, [rbp - SSR_BUF]
    mov esi, 1
    call sbuf_ensure
    add rsp, 8
    pop rdx
    test rax, rax
    js .fail_free
    mov rcx, [rbp - SSR_BUF + ScanBuf.data]
    mov rax, [rbp - SSR_BUF + ScanBuf.len]
    mov [rcx + rax], dl
    inc qword [rbp - SSR_BUF + ScanBuf.len]
    jmp .slow_loop

.esc_u:
    ; Need 4 hex digits at rbx..rbx+3
    lea rax, [rbx + 4]
    cmp rax, r12
    ja .bad_u4
    mov rdi, rbx
    call js_parse_hex4
    test eax, eax
    js .bad_u4
    add rbx, 4

    ; Surrogate pair combining: if 0xD800 <= cp <= 0xDBFF and followed by \uDC00..\uDFFF
    cmp eax, 0xD800
    jb .emit_cp
    cmp eax, 0xDBFF
    ja .emit_cp
    lea rcx, [rbx + 6]
    cmp rcx, r12
    ja .emit_cp
    cmp byte [rbx], '\'
    jne .emit_cp
    cmp byte [rbx + 1], 'u'
    jne .emit_cp
    mov [rbp - SSR_HI], rax
    lea rdi, [rbx + 2]
    call js_parse_hex4
    cmp eax, 0xDC00
    jb .restore_hi
    cmp eax, 0xDFFF
    ja .restore_hi
    ; Combine surrogate pair into 0x10000..0x10FFFF
    add rbx, 6
    mov rcx, [rbp - SSR_HI]
    sub ecx, 0xD800
    shl ecx, 10
    sub eax, 0xDC00
    or eax, ecx
    add eax, 0x10000
    jmp .emit_cp
.restore_hi:
    mov rax, [rbp - SSR_HI]
.emit_cp:
    lea rdi, [rbp - SSR_BUF]
    mov esi, eax
    call sbuf_append_utf8
    test rax, rax
    js .fail_free
    jmp .slow_loop

.bad_u4:
    lea rsi, [rbx - 2]
    sub rsi, [rbp - SSR_BASE]
    mov rdi, [rbp - SSR_DOC]
    call str_byte_to_cp
    lea rdi, [rel js_err_bad_u4]
    mov rsi, [rbp - SSR_DOC]
    mov rdx, rax
    call js_raise_errmsg
    jmp .fail_free

.bad_ctrl:
    mov rdi, [rbp - SSR_BUF + ScanBuf.data]
    call ap_free
.bad_ctrl_no_buf:
    mov rsi, rbx
    sub rsi, [rbp - SSR_BASE]
    mov rdi, [rbp - SSR_DOC]
    call str_byte_to_cp
    lea rdi, [rel js_err_ctrl]
    mov rsi, [rbp - SSR_DOC]
    mov rdx, rax
    call js_raise_errmsg
    jmp .fail

.unterminated:
    mov rdi, [rbp - SSR_BUF + ScanBuf.data]
    call ap_free
.unterminated_no_buf:
    mov rdi, [rbp - SSR_DOC]
    mov rsi, [rbp - SSR_BEGIN]
    call str_byte_to_cp
    lea rdi, [rel js_err_unterm]
    mov rsi, [rbp - SSR_DOC]
    mov rdx, rax
    call js_raise_errmsg
    jmp .fail

.fail_free:
    mov rdi, [rbp - SSR_BUF + ScanBuf.data]
    call ap_free
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC js_scanstring_raw

;; ============================================================================
;; json_scanstring_fn(rdi = args, rsi = nargs) -> (str, next_char_idx) or 0
;; _json.scanstring(string, end, strict=True)
;; ============================================================================
SSF_DOC    equ 8
SSF_END    equ 16
SSF_STRICT equ 24
SSF_NEXTB  equ 32
SSF_STR    equ 40
SSF_NEXTCP equ 48
SSF_FRAME  equ 48                       ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL json_scanstring_fn, SSF_FRAME
    NO_KEYWORDS_RET "scanstring() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov [rbp - SSF_DOC], rax
    mov rcx, [rdi + 8]
    mov [rbp - SSF_END], rcx
    mov qword [rbp - SSF_STRICT], 1
    cmp rsi, 3
    jb .chk_doc
    push rdi
    sub rsp, 8
    mov rdi, [rdi + 16]
    call obj_is_true
    add rsp, 8
    pop rdi
    ERR_M1 .fail
    mov [rbp - SSF_STRICT], rax

.chk_doc:
    ; Parse `end` (Py_ssize_t) BEFORE checking `string` type, matching CPython's
    ; PyArg_ParseTuple("On|i") order (test_json.test_scanstring.test_overflow).
    mov rdi, [rbp - SSF_END]
    V_UNPACK rdi, rdx
    call obj_as_index                   ; err: checked via current_exception below
    cmp rax, -1
    jne .chk_str
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
.chk_str:
    push rax
    sub rsp, 8
    mov rdi, [rbp - SSF_DOC]
    call js_is_str
    mov ecx, eax
    add rsp, 8
    pop rax
    test ecx, ecx
    jz .bad_str
.chk_end:
    ; CPython scanstring requires 0 < end <= len(doc)
    mov rcx, [rbp - SSF_DOC]
    test rax, rax
    jle .bad_end
    cmp rax, [rcx + PyStrObject.ob_length]
    jg .unterm_end

    mov rdi, rcx
    mov rsi, rax
    call str_cp_offset                  ; byte offset of char `end`
    mov rdi, [rbp - SSF_DOC]
    mov rsi, rax
    mov edx, [rbp - SSF_STRICT]
    lea rcx, [rbp - SSF_NEXTB]
    call js_scanstring_raw
    ERR_NULL .fail
    mov [rbp - SSF_STR], rax

    ; Convert next byte offset -> char index
    mov rdi, [rbp - SSF_DOC]
    mov rsi, [rbp - SSF_NEXTB]
    call str_byte_to_cp
    mov [rbp - SSF_NEXTCP], rax

    mov edi, 2
    call tuple_new
    push rax
    sub rsp, 8
    mov rdi, [rbp - SSF_NEXTCP]
    call int_from_i64
    V_PACK rax, rdx
    mov rcx, rax
    add rsp, 8
    pop rax
    mov r8, [rax + PyTupleObject.ob_item]
    mov r9, [rbp - SSF_STR]
    mov [r8], r9
    mov [r8 + 8], rcx
    leave
    ret

.unterm_end:
    mov rdi, [rbp - SSF_DOC]
    mov rsi, [rbp - SSF_END]
    V_UNPACK rsi, rdx
    call obj_as_index                   ; err: already validated as index above
    dec rax
    lea rdi, [rel js_err_unterm]
    mov rsi, [rbp - SSF_DOC]
    mov rdx, rax
    call js_raise_errmsg
    jmp .fail
.bad_str:
    FAIL exc_TypeError_type, "first argument must be a string", .fail
.bad_end:
    FAIL exc_ValueError_type, "end is out of bounds", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC json_scanstring_fn

;; scanner_clear_fields(rdi = PyJsonScannerObject*) -> void
SCF_SELF  equ 8
SCF_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL scanner_clear_fields, SCF_FRAME
    mov [rbp - SCF_SELF], rdi
    mov rax, [rdi + PyJsonScannerObject.js_object_hook]
    mov qword [rdi + PyJsonScannerObject.js_object_hook], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - SCF_SELF]
    mov rax, [rdi + PyJsonScannerObject.js_pairs_hook]
    mov qword [rdi + PyJsonScannerObject.js_pairs_hook], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - SCF_SELF]
    mov rax, [rdi + PyJsonScannerObject.js_parse_float]
    mov qword [rdi + PyJsonScannerObject.js_parse_float], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - SCF_SELF]
    mov rax, [rdi + PyJsonScannerObject.js_parse_int]
    mov qword [rdi + PyJsonScannerObject.js_parse_int], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - SCF_SELF]
    mov rax, [rdi + PyJsonScannerObject.js_parse_constant]
    mov qword [rdi + PyJsonScannerObject.js_parse_constant], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - SCF_SELF]
    mov rax, [rdi + PyJsonScannerObject.js_memo]
    mov qword [rdi + PyJsonScannerObject.js_memo], 0
    XDECREF_V rax, rcx
    leave
    ret
END_FUNC scanner_clear_fields

;; scanner_clear_slot(rdi = PyJsonScannerObject*) -> int (0)
DEF_FUNC_LOCAL scanner_clear_slot
    call scanner_clear_fields
    xor eax, eax
    leave
    ret
END_FUNC scanner_clear_slot

;; scanner_dealloc(rdi = PyJsonScannerObject*) -> void
DEF_FUNC_LOCAL scanner_dealloc, 8       ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, rbx
    call scanner_clear_fields
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC scanner_dealloc

;; scanner_traverse(rdi = PyJsonScannerObject*) -> void
DEF_FUNC_LOCAL scanner_traverse, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyJsonScannerObject.js_object_hook]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyJsonScannerObject.js_pairs_hook]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyJsonScannerObject.js_parse_float]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyJsonScannerObject.js_parse_int]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyJsonScannerObject.js_parse_constant]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyJsonScannerObject.js_memo]
    VISIT_PTR rdi
    pop rbx
    leave
    ret
END_FUNC scanner_traverse

;; scn_get_strict(rdi = self) -> bool
DEF_FUNC_LOCAL scn_get_strict
    lea rax, [rel bool_false]
    cmp qword [rdi + PyJsonScannerObject.js_strict], 0
    je .ret
    lea rax, [rel bool_true]
.ret:
    INCREF rax
    leave
    ret
END_FUNC scn_get_strict

;; scn_get_obj_hook(rdi = self) -> Value
DEF_FUNC_LOCAL scn_get_obj_hook
    mov rax, [rdi + PyJsonScannerObject.js_object_hook]
    INCREF_V rax, rcx
    leave
    ret
END_FUNC scn_get_obj_hook

;; scn_get_pairs_hook(rdi = self) -> Value
DEF_FUNC_LOCAL scn_get_pairs_hook
    mov rax, [rdi + PyJsonScannerObject.js_pairs_hook]
    INCREF_V rax, rcx
    leave
    ret
END_FUNC scn_get_pairs_hook

;; scn_get_parse_float(rdi = self) -> Value
DEF_FUNC_LOCAL scn_get_parse_float
    mov rax, [rdi + PyJsonScannerObject.js_parse_float]
    INCREF_V rax, rcx
    leave
    ret
END_FUNC scn_get_parse_float

;; scn_get_parse_int(rdi = self) -> Value
DEF_FUNC_LOCAL scn_get_parse_int
    mov rax, [rdi + PyJsonScannerObject.js_parse_int]
    INCREF_V rax, rcx
    leave
    ret
END_FUNC scn_get_parse_int

;; scn_get_parse_const(rdi = self) -> Value
DEF_FUNC_LOCAL scn_get_parse_const
    mov rax, [rdi + PyJsonScannerObject.js_parse_constant]
    INCREF_V rax, rcx
    leave
    ret
END_FUNC scn_get_parse_const

;; ============================================================================
;; js_get_req_attr(rdi = obj, rsi = attr_name cstr) -> owned Value or 0
;; Reads a required attribute from context, raising AttributeError if absent.
;; Fails: 0
;; ============================================================================
JGA_OBJ   equ 8
JGA_STR   equ 16
JGA_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL js_get_req_attr, JGA_FRAME
    mov [rbp - JGA_OBJ], rdi
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - JGA_STR], rax
    mov rdi, [rbp - JGA_OBJ]
    mov rsi, rax
    call obj_getattr_opt
    push rax
    sub rsp, 8
    mov rdi, [rbp - JGA_STR]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jnz .ok
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    FAIL exc_AttributeError_type, "context object missing required attribute", .fail
.ok:
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC js_get_req_attr

;; ============================================================================
;; scanner_type_new(rdi = cls, rsi = args, rdx = nargs) -> PyJsonScannerObject* or 0
;; make_scanner(context)
;; ============================================================================
STN_CTX   equ 8
STN_OBJ   equ 16
STN_TMP   equ 24
STN_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL scanner_type_new, STN_FRAME
    NO_KEYWORDS_RET "make_scanner() takes no keyword arguments", .fail
    cmp rdx, 1
    jne .bad_nargs
    mov rax, [rsi]
    mov [rbp - STN_CTX], rax

    mov edi, PyJsonScannerObject_size
    lea rsi, [rel json_scanner_type]
    call gc_alloc
    test rax, rax
    jz .fail
    mov [rbp - STN_OBJ], rax
    mov qword [rax + PyJsonScannerObject.js_strict], 0
    mov qword [rax + PyJsonScannerObject.js_object_hook], 0
    mov qword [rax + PyJsonScannerObject.js_pairs_hook], 0
    mov qword [rax + PyJsonScannerObject.js_parse_float], 0
    mov qword [rax + PyJsonScannerObject.js_parse_int], 0
    mov qword [rax + PyJsonScannerObject.js_parse_constant], 0
    mov qword [rax + PyJsonScannerObject.js_memo], 0

    call dict_new
    mov rcx, [rbp - STN_OBJ]
    mov [rcx + PyJsonScannerObject.js_memo], rax

    ; strict (bool)
    mov rdi, [rbp - STN_CTX]
    lea rsi, [rel js_a_strict]
    call js_get_req_attr
    ERR_NULL .fail_obj
    mov [rbp - STN_TMP], rax
    mov rdi, rax
    call obj_is_true                    ; err: checked via rax < 0 after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - STN_TMP]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    ERR_M1 .fail_obj
    mov rcx, [rbp - STN_OBJ]
    mov [rcx + PyJsonScannerObject.js_strict], rax

    ; object_hook
    mov rdi, [rbp - STN_CTX]
    lea rsi, [rel js_a_obj_hook]
    call js_get_req_attr
    ERR_NULL .fail_obj
    mov rcx, [rbp - STN_OBJ]
    mov [rcx + PyJsonScannerObject.js_object_hook], rax

    ; object_pairs_hook
    mov rdi, [rbp - STN_CTX]
    lea rsi, [rel js_a_pairs_hook]
    call js_get_req_attr
    ERR_NULL .fail_obj
    mov rcx, [rbp - STN_OBJ]
    mov [rcx + PyJsonScannerObject.js_pairs_hook], rax

    ; parse_float
    mov rdi, [rbp - STN_CTX]
    lea rsi, [rel js_a_parse_float]
    call js_get_req_attr
    ERR_NULL .fail_obj
    mov rcx, [rbp - STN_OBJ]
    mov [rcx + PyJsonScannerObject.js_parse_float], rax

    ; parse_int
    mov rdi, [rbp - STN_CTX]
    lea rsi, [rel js_a_parse_int]
    call js_get_req_attr
    ERR_NULL .fail_obj
    mov rcx, [rbp - STN_OBJ]
    mov [rcx + PyJsonScannerObject.js_parse_int], rax

    ; parse_constant
    mov rdi, [rbp - STN_CTX]
    lea rsi, [rel js_a_parse_const]
    call js_get_req_attr
    ERR_NULL .fail_obj
    mov rcx, [rbp - STN_OBJ]
    mov [rcx + PyJsonScannerObject.js_parse_constant], rax

    mov rdi, [rbp - STN_OBJ]
    call gc_track
    mov rax, [rbp - STN_OBJ]
    mov edx, TAG_PTR
    leave
    ret

.fail_obj:
    mov rdi, [rbp - STN_OBJ]
    call obj_decref
    jmp .fail
.bad_nargs:
    FAIL exc_TypeError_type, "make_scanner() takes exactly 1 argument", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC scanner_type_new

;; ============================================================================
;; js_skip_ws(rdi = base, rsi = off, rdx = len) -> rax = new_off
;; Skips JSON whitespace (' ', '\t', '\n', '\r').
;; ============================================================================
DEF_FUNC_BARE js_skip_ws
    mov rax, rsi
.loop:
    cmp rax, rdx
    jae .done
    movzx ecx, byte [rdi + rax]
    cmp ecx, ' '
    je .next
    cmp ecx, 9                          ; '\t'
    je .next
    cmp ecx, 10                         ; '\n'
    je .next
    cmp ecx, 13                         ; '\r'
    je .next
    ret
.next:
    inc rax
    jmp .loop
.done:
    ret
END_FUNC js_skip_ws

;; ============================================================================
;; js_scan_once(rdi = PyJsonScannerObject*, rsi = doc PyStrObject*,
;;              rdx = byte_off, rcx = next_byte_out int64*)
;;   -> rax = owned Value or 0 (StopIteration or JSONDecodeError installed)
;; Recursive-descent JSON value parser matching CPython's scan_once_unicode.
;; Fails: 0
;; ============================================================================
JSO_SCN   equ 8
JSO_DOC   equ 16
JSO_OFF   equ 24
JSO_OUT   equ 32
JSO_BASE  equ 40
JSO_LEN   equ 48
JSO_ARG   equ 56
JSO_NUM   equ 64
JSO_FLOAT equ 72
JSO_FRAME equ 80                        ; + 0 pushes = 80, 16-aligned
DEF_FUNC_LOCAL js_scan_once, JSO_FRAME
    mov [rbp - JSO_SCN], rdi
    mov [rbp - JSO_DOC], rsi
    mov [rbp - JSO_OFF], rdx
    mov [rbp - JSO_OUT], rcx

    lea r8, [rsi + PyStrObject.data]
    mov [rbp - JSO_BASE], r8
    mov r9, [rsi + PyStrObject.ob_size]
    mov [rbp - JSO_LEN], r9

    cmp rdx, r9
    jae .stop_here

    movzx eax, byte [r8 + rdx]
    cmp eax, '"'
    je .do_string
    cmp eax, '{'
    je .do_object
    cmp eax, '['
    je .do_array
    cmp eax, 'n'
    je .do_null
    cmp eax, 't'
    je .do_true
    cmp eax, 'f'
    je .do_false
    cmp eax, 'N'
    je .do_nan
    cmp eax, 'I'
    je .do_inf
    cmp eax, '-'
    je .do_minus
    cmp eax, '0'
    jb .stop_here
    cmp eax, '9'
    jbe .do_number
    jmp .stop_here

.do_string:
    mov rdi, rsi
    lea rsi, [rdx + 1]
    mov r8, [rbp - JSO_SCN]
    mov edx, [r8 + PyJsonScannerObject.js_strict]
    mov rcx, [rbp - JSO_OUT]
    call js_scanstring_raw
    ERR_NULL .fail
    leave
    ret

.do_object:
    mov rax, [gs:ThreadState.c_recursion_depth]
    cmp rax, [rel recursion_limit]
    jge .rec_err
    inc qword [gs:ThreadState.c_recursion_depth]
    mov rdi, [rbp - JSO_SCN]
    mov rsi, [rbp - JSO_DOC]
    mov rdx, [rbp - JSO_OFF]
    inc rdx
    mov rcx, [rbp - JSO_OUT]
    call js_parse_object                ; err: returned directly after depth dec
    dec qword [gs:ThreadState.c_recursion_depth]
    leave
    ret

.do_array:
    mov rax, [gs:ThreadState.c_recursion_depth]
    cmp rax, [rel recursion_limit]
    jge .rec_err
    inc qword [gs:ThreadState.c_recursion_depth]
    mov rdi, [rbp - JSO_SCN]
    mov rsi, [rbp - JSO_DOC]
    mov rdx, [rbp - JSO_OFF]
    inc rdx
    mov rcx, [rbp - JSO_OUT]
    call js_parse_array                 ; err: returned directly after depth dec
    dec qword [gs:ThreadState.c_recursion_depth]
    leave
    ret

.do_null:
    lea rax, [rdx + 4]
    cmp rax, r9
    ja .stop_here
    cmp dword [r8 + rdx], 'null'
    jne .stop_here
    mov [rcx], rax
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret

.do_true:
    lea rax, [rdx + 4]
    cmp rax, r9
    ja .stop_here
    cmp dword [r8 + rdx], 'true'
    jne .stop_here
    mov [rcx], rax
    lea rax, [rel bool_true]
    INCREF rax
    leave
    ret

.do_false:
    lea rax, [rdx + 5]
    cmp rax, r9
    ja .stop_here
    cmp dword [r8 + rdx], 'fals'
    jne .stop_here
    cmp byte [r8 + rdx + 4], 'e'
    jne .stop_here
    mov [rcx], rax
    lea rax, [rel bool_false]
    INCREF rax
    leave
    ret

.do_nan:
    lea rax, [rdx + 3]
    cmp rax, r9
    ja .stop_here
    cmp byte [r8 + rdx + 1], 'a'
    jne .stop_here
    cmp byte [r8 + rdx + 2], 'N'
    jne .stop_here
    mov [rcx], rax
    lea rdi, [rel js_s_NaN]
    jmp .call_const

.do_inf:
    lea rax, [rdx + 8]
    cmp rax, r9
    ja .stop_here
    cmp dword [r8 + rdx], 'Infi'
    jne .stop_here
    cmp dword [r8 + rdx + 4], 'nity'
    jne .stop_here
    mov [rcx], rax
    lea rdi, [rel js_s_Infinity]
    jmp .call_const

.do_minus:
    ; Check -Infinity first, otherwise parse negative number
    lea rax, [rdx + 9]
    cmp rax, r9
    ja .do_number
    cmp dword [r8 + rdx + 1], 'Infi'
    jne .do_number
    cmp dword [r8 + rdx + 5], 'nity'
    jne .do_number
    mov [rcx], rax
    lea rdi, [rel js_s_NegInf]

.call_const:
    call str_from_cstr_heap
    mov [rbp - JSO_ARG], rax
    mov rdi, [rbp - JSO_SCN]
    mov rdi, [rdi + PyJsonScannerObject.js_parse_constant]
    lea rsi, [rbp - JSO_ARG]
    mov edx, 1
    call obj_call_n                     ; err: returned directly after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - JSO_ARG]
    call obj_decref
    add rsp, 8
    pop rax
    leave
    ret

.do_number:
    ; RFC 8259 number: -? (0 | [1-9][0-9]*) (\.[0-9]+)? ([eE][+-]?[0-9]+)?
    mov qword [rbp - JSO_FLOAT], 0
    mov rax, rdx                        ; rax = cursor
    cmp byte [r8 + rax], '-'
    jne .num_int
    inc rax
    cmp rax, r9
    jae .stop_here
.num_int:
    movzx ecx, byte [r8 + rax]
    cmp ecx, '0'
    je .num_zero
    cmp ecx, '1'
    jb .stop_here
    cmp ecx, '9'
    ja .stop_here
    inc rax
.num_int_loop:
    cmp rax, r9
    jae .num_done
    movzx ecx, byte [r8 + rax]
    cmp ecx, '0'
    jb .num_frac
    cmp ecx, '9'
    ja .num_frac
    inc rax
    jmp .num_int_loop
.num_zero:
    inc rax
    cmp rax, r9
    jae .num_done
.num_frac:
    cmp byte [r8 + rax], '.'
    jne .num_exp
    ; Only accept '.' if followed by at least one digit
    lea r10, [rax + 1]
    cmp r10, r9
    jae .num_done
    movzx ecx, byte [r8 + r10]
    cmp ecx, '0'
    jb .num_done
    cmp ecx, '9'
    ja .num_done
    mov qword [rbp - JSO_FLOAT], 1
    lea rax, [r10 + 1]
.num_frac_loop:
    cmp rax, r9
    jae .num_done
    movzx ecx, byte [r8 + rax]
    cmp ecx, '0'
    jb .num_exp
    cmp ecx, '9'
    ja .num_exp
    inc rax
    jmp .num_frac_loop
.num_exp:
    cmp rax, r9
    jae .num_done
    movzx ecx, byte [r8 + rax]
    cmp ecx, 'e'
    je .num_exp_go
    cmp ecx, 'E'
    jne .num_done
.num_exp_go:
    lea r10, [rax + 1]
    cmp r10, r9
    jae .num_done
    movzx ecx, byte [r8 + r10]
    cmp ecx, '+'
    je .num_exp_sign
    cmp ecx, '-'
    jne .num_exp_dig
.num_exp_sign:
    inc r10
    cmp r10, r9
    jae .num_done
    movzx ecx, byte [r8 + r10]
.num_exp_dig:
    cmp ecx, '0'
    jb .num_done
    cmp ecx, '9'
    ja .num_done
    mov qword [rbp - JSO_FLOAT], 1
    lea rax, [r10 + 1]
.num_exp_loop:
    cmp rax, r9
    jae .num_done
    movzx ecx, byte [r8 + rax]
    cmp ecx, '0'
    jb .num_done
    cmp ecx, '9'
    ja .num_done
    inc rax
    jmp .num_exp_loop

.num_done:
    mov rcx, [rbp - JSO_OUT]
    mov [rcx], rax
    ; Slice numeric token string and call parse_float or parse_int
    mov rdx, [rbp - JSO_OFF]
    lea rdi, [r8 + rdx]
    mov rsi, rax
    sub rsi, rdx
    call str_new_heap
    mov [rbp - JSO_NUM], rax
    mov rcx, [rbp - JSO_SCN]
    cmp qword [rbp - JSO_FLOAT], 0
    jne .use_float
    mov rdi, [rcx + PyJsonScannerObject.js_parse_int]
    jmp .call_num
.use_float:
    mov rdi, [rcx + PyJsonScannerObject.js_parse_float]
.call_num:
    lea rsi, [rbp - JSO_NUM]
    mov edx, 1
    call obj_call_n                     ; err: returned directly after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - JSO_NUM]
    call obj_decref
    add rsp, 8
    pop rax
    leave
    ret

.stop_here:
    mov rdi, [rbp - JSO_DOC]
    mov rsi, [rbp - JSO_OFF]
    call str_byte_to_cp
    mov rdi, rax
    call js_raise_stop_iter
    jmp .fail
.rec_err:
    FAIL exc_RecursionError_type, "maximum recursion depth exceeded", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC js_scan_once

;; ============================================================================
;; js_parse_array(rdi = scanner, rsi = doc, rdx = byte_off after '[', rcx = out)
;;   -> PyListObject* or 0
;; Fails: 0
;; ============================================================================
JPA_SCN   equ 8
JPA_DOC   equ 16
JPA_OFF   equ 24
JPA_OUT   equ 32
JPA_BASE  equ 40
JPA_LEN   equ 48
JPA_LIST  equ 56
JPA_VAL   equ 64
JPA_NEXT  equ 72
JPA_FRAME equ 80                        ; + 0 pushes = 80, 16-aligned
DEF_FUNC_LOCAL js_parse_array, JPA_FRAME
    mov [rbp - JPA_SCN], rdi
    mov [rbp - JPA_DOC], rsi
    mov [rbp - JPA_OUT], rcx

    lea r8, [rsi + PyStrObject.data]
    mov [rbp - JPA_BASE], r8
    mov r9, [rsi + PyStrObject.ob_size]
    mov [rbp - JPA_LEN], r9

    ; Skip leading whitespace
    mov rdi, r8
    mov rsi, rdx
    mov rdx, r9
    call js_skip_ws
    mov [rbp - JPA_OFF], rax

    xor edi, edi
    call list_new
    mov [rbp - JPA_LIST], rax

    mov rax, [rbp - JPA_OFF]
    cmp rax, [rbp - JPA_LEN]
    jae .expect_val
    mov r8, [rbp - JPA_BASE]
    cmp byte [r8 + rax], ']'
    je .empty_done

.loop:
    mov rdi, [rbp - JPA_SCN]
    mov rsi, [rbp - JPA_DOC]
    mov rdx, [rbp - JPA_OFF]
    lea rcx, [rbp - JPA_NEXT]
    call js_scan_once                   ; err: StopIteration converted at .check_stop
    test rax, rax
    jz .check_stop
    mov [rbp - JPA_VAL], rax

    mov rdi, [rbp - JPA_LIST]
    mov rsi, rax
    call list_append                    ; err: checked via ERR_M1 after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - JPA_VAL]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    ERR_M1 .fail_list

    ; Skip whitespace after element
    mov rdi, [rbp - JPA_BASE]
    mov rsi, [rbp - JPA_NEXT]
    mov rdx, [rbp - JPA_LEN]
    call js_skip_ws
    mov [rbp - JPA_OFF], rax

    cmp rax, [rbp - JPA_LEN]
    jae .expect_delim
    mov r8, [rbp - JPA_BASE]
    movzx ecx, byte [r8 + rax]
    cmp ecx, ']'
    je .empty_done
    cmp ecx, ','
    jne .expect_delim

    ; Skip whitespace after ','
    inc rax
    mov rdi, r8
    mov rsi, rax
    mov rdx, [rbp - JPA_LEN]
    call js_skip_ws
    mov [rbp - JPA_OFF], rax
    jmp .loop

.empty_done:
    inc rax
    mov rcx, [rbp - JPA_OUT]
    mov [rcx], rax
    mov rax, [rbp - JPA_LIST]
    leave
    ret

.check_stop:
    ; Convert StopIteration from js_scan_once into JSONDecodeError("Expecting value")
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .fail_list
    lea rcx, [rel exc_StopIteration_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .fail_list
    mov qword [gs:ThreadState.current_exception], 0
    mov rdi, rax
    call obj_decref
.expect_val:
    mov rdi, [rbp - JPA_DOC]
    mov rsi, [rbp - JPA_OFF]
    call str_byte_to_cp
    lea rdi, [rel js_err_val]
    mov rsi, [rbp - JPA_DOC]
    mov rdx, rax
    call js_raise_errmsg
    jmp .fail_list

.expect_delim:
    mov rdi, [rbp - JPA_DOC]
    mov rsi, [rbp - JPA_OFF]
    call str_byte_to_cp
    lea rdi, [rel js_err_arr_delim]
    mov rsi, [rbp - JPA_DOC]
    mov rdx, rax
    call js_raise_errmsg
.fail_list:
    mov rdi, [rbp - JPA_LIST]
    call obj_decref
    xor eax, eax
    leave
    ret
END_FUNC js_parse_array

;; ============================================================================
;; js_parse_object(rdi = scanner, rsi = doc, rdx = byte_off after '{', rcx = out)
;;   -> dict or hook result, or 0
;; Fails: 0
;; ============================================================================
JPO_SCN   equ 8
JPO_DOC   equ 16
JPO_OFF   equ 24
JPO_OUT   equ 32
JPO_BASE  equ 40
JPO_LEN   equ 48
JPO_PAIRS equ 56                        ; 1 if using object_pairs_hook, else 0
JPO_ACC   equ 64                        ; list (if pairs_hook) or dict
JPO_KEY   equ 72
JPO_VAL   equ 80
JPO_NEXT  equ 88
JPO_TUP   equ 96
JPO_FRAME equ 96                        ; + 0 pushes = 96, 16-aligned
DEF_FUNC_LOCAL js_parse_object, JPO_FRAME
    mov [rbp - JPO_SCN], rdi
    mov [rbp - JPO_DOC], rsi
    mov [rbp - JPO_OFF], rdx
    mov [rbp - JPO_OUT], rcx

    lea r8, [rsi + PyStrObject.data]
    mov [rbp - JPO_BASE], r8
    mov r9, [rsi + PyStrObject.ob_size]
    mov [rbp - JPO_LEN], r9

    ; Check whether object_pairs_hook is active (!= None)
    lea rcx, [rel none_singleton]
    mov rax, [rdi + PyJsonScannerObject.js_pairs_hook]
    cmp rax, rcx
    je .use_dict
    mov qword [rbp - JPO_PAIRS], 1
    xor edi, edi
    call list_new
    mov [rbp - JPO_ACC], rax
    jmp .skip_init
.use_dict:
    mov qword [rbp - JPO_PAIRS], 0
    call dict_new
    mov [rbp - JPO_ACC], rax

.skip_init:
    mov rdi, [rbp - JPO_BASE]
    mov rsi, [rbp - JPO_OFF]
    mov rdx, [rbp - JPO_LEN]
    call js_skip_ws
    mov [rbp - JPO_OFF], rax

    cmp rax, [rbp - JPO_LEN]
    jae .expect_key
    mov r8, [rbp - JPO_BASE]
    cmp byte [r8 + rax], '}'
    je .close_obj

.loop:
    mov rax, [rbp - JPO_OFF]
    cmp rax, [rbp - JPO_LEN]
    jae .expect_key
    mov r8, [rbp - JPO_BASE]
    cmp byte [r8 + rax], '"'
    jne .expect_key

    ; Parse key string
    mov rdi, [rbp - JPO_DOC]
    lea rsi, [rax + 1]
    mov r9, [rbp - JPO_SCN]
    mov edx, [r9 + PyJsonScannerObject.js_strict]
    lea rcx, [rbp - JPO_NEXT]
    call js_scanstring_raw
    ERR_NULL .fail_acc
    mov [rbp - JPO_KEY], rax

    ; Memoize key in scanner->js_memo to save memory on repeated keys
    mov r9, [rbp - JPO_SCN]
    mov rdi, [r9 + PyJsonScannerObject.js_memo]
    mov rsi, rax
    call dict_get
    ERR_DICT_GET .fail_key
    test rax, rax
    jz .memo_insert
    mov rdi, [rbp - JPO_KEY]
    mov [rbp - JPO_KEY], rax
    call obj_decref
    jmp .expect_colon
.memo_insert:
    mov r9, [rbp - JPO_SCN]
    mov rdi, [r9 + PyJsonScannerObject.js_memo]
    mov rsi, [rbp - JPO_KEY]
    mov rdx, rsi
    call dict_set
    ERR_M1 .fail_key

.expect_colon:
    mov rdi, [rbp - JPO_BASE]
    mov rsi, [rbp - JPO_NEXT]
    mov rdx, [rbp - JPO_LEN]
    call js_skip_ws
    mov [rbp - JPO_OFF], rax
    cmp rax, [rbp - JPO_LEN]
    jae .bad_colon
    mov r8, [rbp - JPO_BASE]
    cmp byte [r8 + rax], ':'
    jne .bad_colon

    ; Skip whitespace after ':'
    inc rax
    mov rdi, r8
    mov rsi, rax
    mov rdx, [rbp - JPO_LEN]
    call js_skip_ws
    mov [rbp - JPO_OFF], rax

    ; Parse value
    mov rdi, [rbp - JPO_SCN]
    mov rsi, [rbp - JPO_DOC]
    mov rdx, rax
    lea rcx, [rbp - JPO_NEXT]
    call js_scan_once                   ; err: StopIteration converted at .check_stop_val
    test rax, rax
    jz .check_stop_val
    mov [rbp - JPO_VAL], rax

    ; Store (key, val) in pairs list or dict
    cmp qword [rbp - JPO_PAIRS], 0
    jne .append_pair
    mov rdi, [rbp - JPO_ACC]
    mov rsi, [rbp - JPO_KEY]
    mov rdx, [rbp - JPO_VAL]
    call dict_set                       ; err: checked via ERR_M1 after decrefs
    push rax
    sub rsp, 8
    mov rdi, [rbp - JPO_KEY]
    call obj_decref
    mov rax, [rbp - JPO_VAL]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    ERR_M1 .fail_acc
    jmp .after_pair

.append_pair:
    mov edi, 2
    call tuple_new
    mov [rbp - JPO_TUP], rax
    mov r8, [rax + PyTupleObject.ob_item]
    mov r9, [rbp - JPO_KEY]
    mov [r8], r9                        ; transfers ownership
    mov r9, [rbp - JPO_VAL]
    mov [r8 + 8], r9                    ; transfers ownership
    mov rdi, [rbp - JPO_ACC]
    mov rsi, rax
    call list_append                    ; err: checked via ERR_M1 after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - JPO_TUP]
    call obj_decref
    add rsp, 8
    pop rax
    ERR_M1 .fail_acc

.after_pair:
    mov rdi, [rbp - JPO_BASE]
    mov rsi, [rbp - JPO_NEXT]
    mov rdx, [rbp - JPO_LEN]
    call js_skip_ws
    mov [rbp - JPO_OFF], rax
    cmp rax, [rbp - JPO_LEN]
    jae .expect_delim
    mov r8, [rbp - JPO_BASE]
    movzx ecx, byte [r8 + rax]
    cmp ecx, '}'
    je .close_obj
    cmp ecx, ','
    jne .expect_delim

    inc rax
    mov rdi, r8
    mov rsi, rax
    mov rdx, [rbp - JPO_LEN]
    call js_skip_ws
    mov [rbp - JPO_OFF], rax
    jmp .loop

.close_obj:
    inc rax
    mov rcx, [rbp - JPO_OUT]
    mov [rcx], rax

    ; Apply object_pairs_hook or object_hook if set
    cmp qword [rbp - JPO_PAIRS], 0
    jne .run_pairs_hook
    mov r8, [rbp - JPO_SCN]
    mov rdi, [r8 + PyJsonScannerObject.js_object_hook]
    lea rcx, [rel none_singleton]
    cmp rdi, rcx
    je .ret_acc
    jmp .call_hook
.run_pairs_hook:
    mov r8, [rbp - JPO_SCN]
    mov rdi, [r8 + PyJsonScannerObject.js_pairs_hook]
.call_hook:
    lea rsi, [rbp - JPO_ACC]
    mov edx, 1
    call obj_call_n                     ; err: returned directly after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - JPO_ACC]
    call obj_decref
    add rsp, 8
    pop rax
    leave
    ret

.ret_acc:
    mov rax, [rbp - JPO_ACC]
    leave
    ret

.check_stop_val:
    mov rdi, [rbp - JPO_KEY]
    call obj_decref
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .fail_acc
    lea rcx, [rel exc_StopIteration_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .fail_acc
    mov qword [gs:ThreadState.current_exception], 0
    mov rdi, rax
    call obj_decref
    mov rdi, [rbp - JPO_DOC]
    mov rsi, [rbp - JPO_OFF]
    call str_byte_to_cp
    lea rdi, [rel js_err_val]
    mov rsi, [rbp - JPO_DOC]
    mov rdx, rax
    call js_raise_errmsg
    jmp .fail_acc

.bad_colon:
    mov rdi, [rbp - JPO_KEY]
    call obj_decref
    mov rdi, [rbp - JPO_DOC]
    mov rsi, [rbp - JPO_OFF]
    call str_byte_to_cp
    lea rdi, [rel js_err_colon]
    mov rsi, [rbp - JPO_DOC]
    mov rdx, rax
    call js_raise_errmsg
    jmp .fail_acc

.expect_key:
    mov rdi, [rbp - JPO_DOC]
    mov rsi, [rbp - JPO_OFF]
    call str_byte_to_cp
    lea rdi, [rel js_err_prop]
    mov rsi, [rbp - JPO_DOC]
    mov rdx, rax
    call js_raise_errmsg
    jmp .fail_acc

.expect_delim:
    mov rdi, [rbp - JPO_DOC]
    mov rsi, [rbp - JPO_OFF]
    call str_byte_to_cp
    lea rdi, [rel js_err_obj_delim]
    mov rsi, [rbp - JPO_DOC]
    mov rdx, rax
    call js_raise_errmsg
    jmp .fail_acc

.fail_key:
    mov rdi, [rbp - JPO_KEY]
    call obj_decref
.fail_acc:
    mov rdi, [rbp - JPO_ACC]
    call obj_decref
    xor eax, eax
    leave
    ret
END_FUNC js_parse_object

;; ============================================================================
;; scanner_call(rdi = PyJsonScannerObject*, rsi = args, rdx = nargs)
;;   -> (value, next_char_idx) tuple or 0 (StopIteration / JSONDecodeError)
;; ============================================================================
SC_SELF   equ 8
SC_DOC    equ 16
SC_IDX    equ 24
SC_NEXTB  equ 32
SC_VAL    equ 40
SC_NEXTCP equ 48
SC_FRAME  equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL scanner_call, SC_FRAME
    NO_KEYWORDS_RET "Scanner.__call__() takes no keyword arguments", .fail
    cmp rdx, 2
    jne .bad_nargs
    mov [rbp - SC_SELF], rdi
    mov rax, [rsi]
    mov [rbp - SC_DOC], rax
    mov rcx, [rsi + 8]
    mov [rbp - SC_IDX], rcx

    mov rdi, rax
    call js_is_str
    test eax, eax
    jz .bad_str

    mov rdi, [rbp - SC_IDX]
    V_UNPACK rdi, rdx
    call obj_as_index                   ; err: checked via current_exception below
    cmp rax, -1
    jne .chk_idx
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
.chk_idx:
    test rax, rax
    js .stop_neg
    mov rcx, [rbp - SC_DOC]
    cmp rax, [rcx + PyStrObject.ob_length]
    jge .stop_oob

    mov rdi, rcx
    mov rsi, rax
    call str_cp_offset                  ; byte offset

    mov rdi, [rbp - SC_SELF]
    mov rsi, [rbp - SC_DOC]
    mov rdx, rax
    lea rcx, [rbp - SC_NEXTB]
    call js_scan_once                   ; err: checked via test rax, rax below
    mov [rbp - SC_VAL], rax

    ; Clear memo dict after every top-level scan (matches CPython's PyDict_Clear)
    push rax
    sub rsp, 8
    call dict_new
    mov rcx, [rbp - SC_SELF]
    mov rdi, [rcx + PyJsonScannerObject.js_memo]
    mov [rcx + PyJsonScannerObject.js_memo], rax
    test rdi, rdi
    jz .no_old_memo
    call obj_decref
.no_old_memo:
    add rsp, 8
    pop rax

    test rax, rax
    jz .fail

    mov rdi, [rbp - SC_DOC]
    mov rsi, [rbp - SC_NEXTB]
    call str_byte_to_cp
    mov [rbp - SC_NEXTCP], rax

    mov edi, 2
    call tuple_new
    push rax
    sub rsp, 8
    mov rdi, [rbp - SC_NEXTCP]
    call int_from_i64
    V_PACK rax, rdx
    mov rcx, rax
    add rsp, 8
    pop rax
    mov r8, [rax + PyTupleObject.ob_item]
    mov r9, [rbp - SC_VAL]
    mov [r8], r9
    mov [r8 + 8], rcx
    leave
    ret

.stop_neg:
.stop_oob:
    mov rdi, rax
    call js_raise_stop_iter
    jmp .fail
.bad_nargs:
    FAIL exc_TypeError_type, "Scanner.__call__() takes exactly 2 arguments", .fail
.bad_str:
    FAIL exc_TypeError_type, "first argument must be a string", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC scanner_call

;; ============================================================================
;; js_add_ro_getset(rdi = dict, rsi = name cstr, rdx = getter fn, rcx = owner) -> void
;; ============================================================================
JRG_DICT  equ 8
JRG_GET   equ 16
JRG_OWN   equ 24
JRG_KEY   equ 32
JRG_VAL   equ 40
JRG_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL js_add_ro_getset, JRG_FRAME
    mov [rbp - JRG_DICT], rdi
    mov [rbp - JRG_GET], rdx
    mov [rbp - JRG_OWN], rcx
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - JRG_KEY], rax
    mov rdi, [rbp - JRG_GET]
    xor esi, esi
    mov rdx, rax
    call getset_descr_new
    mov [rbp - JRG_VAL], rax
    mov rcx, [rbp - JRG_OWN]
    mov [rax + PyGetSetDescrObject.gs_owner], rcx
    mov rdi, [rbp - JRG_DICT]
    mov rsi, [rbp - JRG_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - JRG_KEY]
    call obj_decref
    mov rdi, [rbp - JRG_VAL]
    call obj_decref
    leave
    ret
END_FUNC js_add_ro_getset

;; ============================================================================
;; js_add_mod_fn(rdi = dict, rsi = name cstr, rdx = fn, ecx = min, r8d = max,
;;               r9 = modname_str) -> void
;; ============================================================================
JMF_DICT  equ 8
JMF_NAME  equ 16
JMF_MOD   equ 24
JMF_KEY   equ 32
JMF_VAL   equ 40
JMF_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL js_add_mod_fn, JMF_FRAME
    mov [rbp - JMF_DICT], rdi
    mov [rbp - JMF_NAME], rsi
    mov [rbp - JMF_MOD], r9
    mov rdi, rdx
    mov edx, ecx
    mov ecx, r8d
    call builtin_func_new_checked
    mov [rbp - JMF_VAL], rax
    ; Stamp __module__ = "_json" (checked by test_json.test_speedups)
    mov rcx, [rbp - JMF_MOD]
    INCREF rcx
    mov [rax + PyBuiltinObject.func_module], rcx
    mov rdi, [rbp - JMF_NAME]
    call str_from_cstr_heap
    mov [rbp - JMF_KEY], rax
    mov rdi, [rbp - JMF_DICT]
    mov rsi, rax
    mov rdx, [rbp - JMF_VAL]
    call dict_set_str
    mov rdi, [rbp - JMF_KEY]
    call obj_decref
    mov rdi, [rbp - JMF_VAL]
    call obj_decref
    leave
    ret
END_FUNC js_add_mod_fn

;; ============================================================================
;; json_module_create() -> PyModuleObject* (_json)
;; ============================================================================
JMC_KEY   equ 8
JMC_MODN  equ 16
JMC_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
global json_module_create
DEF_FUNC json_module_create, JMC_FRAME
    push rbx
    push r12

    ; 1. Populate json_scanner_type.tp_dict
    call dict_new
    mov rbx, rax

    lea rcx, [rel json_scanner_type]
    mov rdi, rbx
    lea rsi, [rel js_a_strict]
    lea rdx, [rel scn_get_strict]
    call js_add_ro_getset

    lea rcx, [rel json_scanner_type]
    mov rdi, rbx
    lea rsi, [rel js_a_obj_hook]
    lea rdx, [rel scn_get_obj_hook]
    call js_add_ro_getset

    lea rcx, [rel json_scanner_type]
    mov rdi, rbx
    lea rsi, [rel js_a_pairs_hook]
    lea rdx, [rel scn_get_pairs_hook]
    call js_add_ro_getset

    lea rcx, [rel json_scanner_type]
    mov rdi, rbx
    lea rsi, [rel js_a_parse_float]
    lea rdx, [rel scn_get_parse_float]
    call js_add_ro_getset

    lea rcx, [rel json_scanner_type]
    mov rdi, rbx
    lea rsi, [rel js_a_parse_int]
    lea rdx, [rel scn_get_parse_int]
    call js_add_ro_getset

    lea rcx, [rel json_scanner_type]
    mov rdi, rbx
    lea rsi, [rel js_a_parse_const]
    lea rdx, [rel scn_get_parse_const]
    call js_add_ro_getset

    lea rax, [rel json_scanner_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ; 2. Populate json_encoder_type.tp_dict
    call json_encoder_init_type

    ; 3. Build _json module dict
    call dict_new
    mov r12, rax

    lea rdi, [rel js_n_module]
    call str_from_cstr_heap
    mov [rbp - JMC_MODN], rax

    mov rdi, r12
    lea rsi, [rel js_n_enc_bs]
    lea rdx, [rel json_encode_basestring_fn]
    mov ecx, 1
    mov r8d, 1
    mov r9, [rbp - JMC_MODN]
    call js_add_mod_fn

    mov rdi, r12
    lea rsi, [rel js_n_enc_bs_ascii]
    lea rdx, [rel json_encode_basestring_ascii_fn]
    mov ecx, 1
    mov r8d, 1
    mov r9, [rbp - JMC_MODN]
    call js_add_mod_fn

    mov rdi, r12
    lea rsi, [rel js_n_scanstring]
    lea rdx, [rel json_scanstring_fn]
    mov ecx, 2
    mov r8d, 3
    mov r9, [rbp - JMC_MODN]
    call js_add_mod_fn

    ; make_scanner
    lea rdi, [rel js_n_make_scanner]
    call str_from_cstr_heap
    mov [rbp - JMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel json_scanner_type]
    call dict_set_str
    mov rdi, [rbp - JMC_KEY]
    call obj_decref

    ; make_encoder
    lea rdi, [rel js_n_make_encoder]
    call str_from_cstr_heap
    mov [rbp - JMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel json_encoder_type]
    call dict_set_str
    mov rdi, [rbp - JMC_KEY]
    call obj_decref

    ; Wrap dict in PyModuleObject
    mov rdi, [rbp - JMC_MODN]
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - JMC_MODN]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC json_module_create

section .data
align 8
global json_scanner_type
json_scanner_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq js_tp_name                       ; tp_name
    dq PyJsonScannerObject_size         ; tp_basicsize
    dq scanner_dealloc                  ; tp_dealloc
    dq 0                                ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq scanner_call                     ; tp_call
    dq instance_getattr                 ; tp_getattr
    dq instance_setattr                 ; tp_setattr
    dq 0                                ; tp_richcompare
    dq 0                                ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init
    dq scanner_type_new                 ; tp_new
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict (set in json_module_create)
    dq 0                                ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_MRO_HAS_DATA_DESCR ; tp_flags
    dq 0                                ; tp_bases
    dq scanner_traverse                 ; tp_traverse
    dq scanner_clear_slot               ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer

section .rodata
js_n_module:        db "_json", 0
js_tp_name:         db "_json.Scanner", 0
js_n_enc_bs:        db "encode_basestring", 0
js_n_enc_bs_ascii:  db "encode_basestring_ascii", 0
js_n_scanstring:    db "scanstring", 0
js_n_make_scanner:  db "make_scanner", 0
js_n_make_encoder:  db "make_encoder", 0

js_a_strict:        db "strict", 0
js_a_obj_hook:      db "object_hook", 0
js_a_pairs_hook:    db "object_pairs_hook", 0
js_a_parse_float:   db "parse_float", 0
js_a_parse_int:     db "parse_int", 0
js_a_parse_const:   db "parse_constant", 0

js_s_json_decoder:  db "json.decoder", 0
js_s_JSONDecodeError: db "JSONDecodeError", 0
js_s_NaN:           db "NaN", 0
js_s_Infinity:      db "Infinity", 0
js_s_NegInf:        db "-Infinity", 0

js_err_unterm:      db "Unterminated string starting at", 0
js_err_ctrl:        db "Invalid control character at", 0
js_err_bad_esc:     db "Invalid \escape", 0
js_err_bad_u4:      db "Invalid \uXXXX escape", 0
js_err_val:         db "Expecting value", 0
js_err_arr_delim:   db "Expecting ',' delimiter", 0
js_err_obj_delim:   db "Expecting ',' delimiter", 0
js_err_prop:        db "Expecting property name enclosed in double quotes", 0
js_err_colon:       db "Expecting ':' delimiter", 0
