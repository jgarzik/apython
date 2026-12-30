; json_encode.asm - native `_json` encoding functions and `_json.Encoder`.
;
; Implements CPython's Modules/_json.c encoder side in x86-64 assembly:
;   - `encode_basestring(string)`
;   - `encode_basestring_ascii(string)`
;   - `make_encoder` (`_json.Encoder` GC-tracked callable type)
;     supporting markers circular-reference detection, default fallback,
;     custom string encoder (with fast path for native basestring encoders),
;     key_separator, item_separator, sort_keys, skipkeys, allow_nan,
;     and readonly attributes (markers, default, encoder, indent,
;     key_separator, item_separator, sort_keys, skipkeys).

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"


extern ap_free
extern ap_malloc
extern ap_memcpy
extern ap_realloc
extern bool_false
extern bool_true
extern call_iternext
extern dict_del_opt
extern dict_get
extern dict_new
extern dict_set
extern dict_set_str
extern dict_type
extern exc_RecursionError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern float_repr
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern get_iterator
extern getset_descr_new
extern instance_getattr
extern instance_setattr
extern int_repr
extern list_append
extern list_new
extern math_bind_kw_named
extern obj_as_index
extern obj_call_n
extern obj_decref
extern obj_getattr_opt
extern obj_is_true
extern exc_isinstance
extern exc_format
extern set_exception
extern set_type_error_with_typename
extern str_from_cstr_heap
extern str_new_heap
extern tuple_new
extern type_stamp_methods
extern type_type

; PyJsonEncoderObject (96 bytes, GC-tracked)
struc PyJsonEncoderObject
    OB_HEAD
    .je_markers:        resq 1  ; +24  dict or none_singleton (owned)
    .je_default:        resq 1  ; +32  callable or none_singleton (owned)
    .je_encoder:        resq 1  ; +40  callable (owned)
    .je_indent:         resq 1  ; +48  Value (owned, stored as readonly attr)
    .je_key_sep:        resq 1  ; +56  PyStrObject* (owned)
    .je_item_sep:       resq 1  ; +64  PyStrObject* (owned)
    .je_sort_keys:      resq 1  ; +72  0 or 1
    .je_skipkeys:       resq 1  ; +80  0 or 1
    .je_allow_nan:      resq 1  ; +88  0 or 1
    .je_fast_mode:      resq 1  ; +96  0=generic, 1=basestring, 2=basestring_ascii
endstruc

; Dynamic byte buffer for string/JSON chunk building (24 bytes on stack)
struc JsonBuf
    .data:  resq 1              ; +0  char* (heap)
    .len:   resq 1              ; +8  current length
    .cap:   resq 1              ; +16 allocated capacity
endstruc

section .text

;; ============================================================================
;; jbuf_init(rdi = JsonBuf*, rsi = initial_cap) -> int (0 ok, -1 oom)
;; ============================================================================
JBI_BUF   equ 8
JBI_CAP   equ 16
JBI_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL jbuf_init, JBI_FRAME
    mov [rbp - JBI_BUF], rdi
    cmp rsi, 64
    jae .cap_ok
    mov esi, 64
.cap_ok:
    mov [rbp - JBI_CAP], rsi
    mov rdi, rsi
    call ap_malloc
    test rax, rax
    jz .oom
    mov rcx, [rbp - JBI_BUF]
    mov [rcx + JsonBuf.data], rax
    mov qword [rcx + JsonBuf.len], 0
    mov rdx, [rbp - JBI_CAP]
    mov [rcx + JsonBuf.cap], rdx
    xor eax, eax
    leave
    ret
.oom:
    mov rax, -1
    leave
    ret
END_FUNC jbuf_init

;; ============================================================================
;; jbuf_ensure(rdi = JsonBuf*, rsi = extra_bytes) -> int (0 ok, -1 oom)
;; ============================================================================
JBE_BUF   equ 8
JBE_NEED  equ 16
JBE_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL jbuf_ensure, JBE_FRAME
    mov rax, [rdi + JsonBuf.len]
    add rax, rsi
    cmp rax, [rdi + JsonBuf.cap]
    jbe .ok
    mov [rbp - JBE_BUF], rdi
    mov rcx, [rdi + JsonBuf.cap]
.grow:
    shl rcx, 1
    cmp rcx, rax
    jb .grow
    mov [rbp - JBE_NEED], rcx
    mov rdi, [rdi + JsonBuf.data]
    mov rsi, rcx
    call ap_realloc
    test rax, rax
    jz .oom
    mov rcx, [rbp - JBE_BUF]
    mov [rcx + JsonBuf.data], rax
    mov rdx, [rbp - JBE_NEED]
    mov [rcx + JsonBuf.cap], rdx
.ok:
    xor eax, eax
    leave
    ret
.oom:
    mov rax, -1
    leave
    ret
END_FUNC jbuf_ensure

;; ============================================================================
;; jbuf_append_bytes(rdi = JsonBuf*, rsi = src, rdx = len) -> int (0 ok, -1 oom)
;; ============================================================================
JBA_BUF   equ 8
JBA_SRC   equ 16
JBA_LEN   equ 24
JBA_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL jbuf_append_bytes, JBA_FRAME
    test rdx, rdx
    jz .ok
    mov [rbp - JBA_BUF], rdi
    mov [rbp - JBA_SRC], rsi
    mov [rbp - JBA_LEN], rdx
    mov rsi, rdx
    call jbuf_ensure
    test rax, rax
    js .fail
    mov rcx, [rbp - JBA_BUF]
    mov rdi, [rcx + JsonBuf.data]
    add rdi, [rcx + JsonBuf.len]
    mov rsi, [rbp - JBA_SRC]
    mov rdx, [rbp - JBA_LEN]
    call ap_memcpy
    mov rcx, [rbp - JBA_BUF]
    mov rdx, [rbp - JBA_LEN]
    add [rcx + JsonBuf.len], rdx
.ok:
    xor eax, eax
    leave
    ret
.fail:
    mov rax, -1
    leave
    ret
END_FUNC jbuf_append_bytes

;; ============================================================================
;; jbuf_append_u4(rdi = JsonBuf*, esi = u16 code unit) -> int (0 ok, -1 oom)
;; Appends "\uXXXX" (6 lowercase hex bytes).
;; ============================================================================
JBU_BUF   equ 8
JBU_CP    equ 16
JBU_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL jbuf_append_u4, JBU_FRAME
    mov [rbp - JBU_BUF], rdi
    mov [rbp - JBU_CP], rsi
    mov esi, 6
    call jbuf_ensure
    test rax, rax
    js .fail
    mov rcx, [rbp - JBU_BUF]
    mov rdi, [rcx + JsonBuf.data]
    add rdi, [rcx + JsonBuf.len]
    add qword [rcx + JsonBuf.len], 6
    mov byte [rdi], '\'
    mov byte [rdi + 1], 'u'
    lea r8, [rel je_hex_digits]
    mov eax, [rbp - JBU_CP]
    mov edx, eax
    shr edx, 12
    and edx, 15
    mov dl, [r8 + rdx]
    mov [rdi + 2], dl
    mov edx, eax
    shr edx, 8
    and edx, 15
    mov dl, [r8 + rdx]
    mov [rdi + 3], dl
    mov edx, eax
    shr edx, 4
    and edx, 15
    mov dl, [r8 + rdx]
    mov [rdi + 4], dl
    and eax, 15
    mov dl, [r8 + rax]
    mov [rdi + 5], dl
    xor eax, eax
    leave
    ret
.fail:
    mov rax, -1
    leave
    ret
END_FUNC jbuf_append_u4

;; ============================================================================
;; je_is_str(rdi = Value) -> eax = 1 if str or str subclass, 0 otherwise
;; ============================================================================
DEF_FUNC_BARE_LOCAL je_is_str
    V_TEST_PTR rdi, rax
    ja .no
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    setnz al
    movzx eax, al
    ret
.no:
    xor eax, eax
    ret
END_FUNC je_is_str

;; ============================================================================
;; json_encode_str_into_buf(rdi = PyStrObject*, rsi = JsonBuf*, edx = ascii_only)
;;   -> int (0 ok, -1 oom)
;; Escapes a Python str into JSON quoted form inside JsonBuf.
;; ============================================================================
ESB_SRC   equ 8
ESB_END   equ 16
ESB_BUF   equ 24
ESB_ASC   equ 32
ESB_CP    equ 40
ESB_FRAME equ 48                        ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL json_encode_str_into_buf, ESB_FRAME
    push rbx
    push r12
    mov [rbp - ESB_BUF], rsi
    mov [rbp - ESB_ASC], rdx

    lea rbx, [rdi + PyStrObject.data]
    mov r12, [rdi + PyStrObject.ob_size]
    add r12, rbx                        ; r12 = end ptr
    mov [rbp - ESB_END], r12

    ; Ensure space for opening quote
    mov rdi, rsi
    mov esi, 2
    call jbuf_ensure
    test rax, rax
    js .fail
    mov rcx, [rbp - ESB_BUF]
    mov rdx, [rcx + JsonBuf.data]
    mov rax, [rcx + JsonBuf.len]
    mov byte [rdx + rax], '"'
    inc qword [rcx + JsonBuf.len]

.loop:
    cmp rbx, r12
    jae .close_quote
    movzx eax, byte [rbx]

    ; Fast path: printable ASCII other than '"' and '\'
    cmp eax, 0x20
    jb .ctrl
    cmp eax, '"'
    je .esc_quote
    cmp eax, '\'
    je .esc_bs
    cmp eax, 0x7F
    jb .plain_byte

    ; DEL, or the first byte of a longer character
    cmp qword [rbp - ESB_ASC], 0
    je .plain_byte                      ; ensure_ascii=False: pass UTF-8 straight through
    cmp eax, 0x7F
    je .ctrl                            ; not printable, so \u007f

    ; Decode UTF-8 sequence starting at rbx -> code point in eax, advance rbx
    cmp eax, 0xE0
    jb .utf8_2
    cmp eax, 0xF0
    jb .utf8_3
    ; 4-byte UTF-8 -> astral code point -> UTF-16 surrogate pair
    and eax, 0x07
    shl eax, 18
    movzx ecx, byte [rbx + 1]
    and ecx, 0x3F
    shl ecx, 12
    or eax, ecx
    movzx ecx, byte [rbx + 2]
    and ecx, 0x3F
    shl ecx, 6
    or eax, ecx
    movzx ecx, byte [rbx + 3]
    and ecx, 0x3F
    or eax, ecx
    add rbx, 4
    sub eax, 0x10000
    mov [rbp - ESB_CP], rax
    shr eax, 10
    or eax, 0xD800
    mov rdi, [rbp - ESB_BUF]
    mov esi, eax
    call jbuf_append_u4
    test rax, rax
    js .fail
    mov rax, [rbp - ESB_CP]
    and eax, 0x3FF
    or eax, 0xDC00
    mov rdi, [rbp - ESB_BUF]
    mov esi, eax
    call jbuf_append_u4
    test rax, rax
    js .fail
    jmp .loop

.utf8_2:
    and eax, 0x1F
    shl eax, 6
    movzx ecx, byte [rbx + 1]
    and ecx, 0x3F
    or eax, ecx
    add rbx, 2
    mov rdi, [rbp - ESB_BUF]
    mov esi, eax
    call jbuf_append_u4
    test rax, rax
    js .fail
    jmp .loop

.utf8_3:
    and eax, 0x0F
    shl eax, 12
    movzx ecx, byte [rbx + 1]
    and ecx, 0x3F
    shl ecx, 6
    or eax, ecx
    movzx ecx, byte [rbx + 2]
    and ecx, 0x3F
    or eax, ecx
    add rbx, 3
    mov rdi, [rbp - ESB_BUF]
    mov esi, eax
    call jbuf_append_u4
    test rax, rax
    js .fail
    jmp .loop

.plain_byte:
    ; Copy maximal run of safe bytes in one shot
    mov [rbp - ESB_SRC], rbx
    inc rbx
.run_scan:
    cmp rbx, r12
    jae .run_emit
    movzx eax, byte [rbx]
    cmp eax, 0x20
    jb .run_emit
    cmp eax, '"'
    je .run_emit
    cmp eax, '\'
    je .run_emit
    cmp qword [rbp - ESB_ASC], 0
    je .run_next
    cmp eax, 0x7F
    jae .run_emit
.run_next:
    inc rbx
    jmp .run_scan
.run_emit:
    mov rdi, [rbp - ESB_BUF]
    mov rsi, [rbp - ESB_SRC]
    mov rdx, rbx
    sub rdx, rsi
    call jbuf_append_bytes
    test rax, rax
    js .fail
    jmp .loop

.esc_quote:
    inc rbx
    lea rsi, [rel je_s_esc_quote]
    jmp .emit_2
.esc_bs:
    inc rbx
    lea rsi, [rel je_s_esc_bs]
    jmp .emit_2

.ctrl:
    inc rbx
    cmp eax, 8
    je .esc_b
    cmp eax, 12
    je .esc_f
    cmp eax, 10
    je .esc_n
    cmp eax, 13
    je .esc_r
    cmp eax, 9
    je .esc_t
    mov rdi, [rbp - ESB_BUF]
    mov esi, eax
    call jbuf_append_u4
    test rax, rax
    js .fail
    jmp .loop
.esc_b:
    lea rsi, [rel je_s_esc_b]
    jmp .emit_2
.esc_f:
    lea rsi, [rel je_s_esc_f]
    jmp .emit_2
.esc_n:
    lea rsi, [rel je_s_esc_n]
    jmp .emit_2
.esc_r:
    lea rsi, [rel je_s_esc_r]
    jmp .emit_2
.esc_t:
    lea rsi, [rel je_s_esc_t]
.emit_2:
    mov rdi, [rbp - ESB_BUF]
    mov edx, 2
    call jbuf_append_bytes
    test rax, rax
    js .fail
    jmp .loop

.close_quote:
    mov rdi, [rbp - ESB_BUF]
    mov esi, 1
    call jbuf_ensure
    test rax, rax
    js .fail
    mov rcx, [rbp - ESB_BUF]
    mov rdx, [rcx + JsonBuf.data]
    mov rax, [rcx + JsonBuf.len]
    mov byte [rdx + rax], '"'
    inc qword [rcx + JsonBuf.len]
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC json_encode_str_into_buf

;; ============================================================================
;; json_encode_basestring_common(rdi = args, rsi = nargs, edx = ascii_only)
;;   -> PyStrObject* or 0
;; ============================================================================
EBC_ASC   equ 8
EBC_BUF   equ 32                        ; 24-byte JsonBuf at [rbp-32..rbp-9]
EBC_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL json_encode_basestring_common, EBC_FRAME
    mov [rbp - EBC_ASC], rdx
    NO_KEYWORDS_RET "encode_basestring() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call je_is_str
    test eax, eax
    jz .bad_type

    ; Initialize JsonBuf sized to ob_size + 16
    push rdi
    sub rsp, 8
    mov rsi, [rdi + PyStrObject.ob_size]
    add rsi, 16
    lea rdi, [rbp - EBC_BUF]
    call jbuf_init
    add rsp, 8
    pop rdi
    test rax, rax
    js .fail

    lea rsi, [rbp - EBC_BUF]
    mov rdx, [rbp - EBC_ASC]
    call json_encode_str_into_buf
    test rax, rax
    js .fail_free

    mov rdi, [rbp - EBC_BUF + JsonBuf.data]
    mov rsi, [rbp - EBC_BUF + JsonBuf.len]
    call str_new_heap
    push rax
    sub rsp, 8
    mov rdi, [rbp - EBC_BUF + JsonBuf.data]
    call ap_free
    add rsp, 8
    pop rax
    leave
    ret

.fail_free:
    mov rdi, [rbp - EBC_BUF + JsonBuf.data]
    call ap_free
    jmp .fail
.bad_type:
    mov rdx, rdi
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "first argument must be a string, not %T"
    call exc_format
.fail:
    xor eax, eax
    leave
    ret
END_FUNC json_encode_basestring_common

;; ============================================================================
;; json_encode_basestring_fn(rdi = args, rsi = nargs) -> str or 0
;; ============================================================================
global json_encode_basestring_fn
DEF_FUNC json_encode_basestring_fn
    xor edx, edx
    call json_encode_basestring_common
    leave
    ret
END_FUNC json_encode_basestring_fn

;; ============================================================================
;; json_encode_basestring_ascii_fn(rdi = args, rsi = nargs) -> str or 0
;; ============================================================================
global json_encode_basestring_ascii_fn
DEF_FUNC json_encode_basestring_ascii_fn
    mov edx, 1
    call json_encode_basestring_common
    leave
    ret
END_FUNC json_encode_basestring_ascii_fn

;; ============================================================================
;; _json.Encoder lifecycle (clear, dealloc, traverse, getters, new)
;; ============================================================================

;; encoder_clear_fields(rdi = PyJsonEncoderObject*) -> void
ECF_SELF  equ 8
ECF_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL encoder_clear_fields, ECF_FRAME
    mov [rbp - ECF_SELF], rdi
    mov rax, [rdi + PyJsonEncoderObject.je_markers]
    mov qword [rdi + PyJsonEncoderObject.je_markers], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - ECF_SELF]
    mov rax, [rdi + PyJsonEncoderObject.je_default]
    mov qword [rdi + PyJsonEncoderObject.je_default], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - ECF_SELF]
    mov rax, [rdi + PyJsonEncoderObject.je_encoder]
    mov qword [rdi + PyJsonEncoderObject.je_encoder], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - ECF_SELF]
    mov rax, [rdi + PyJsonEncoderObject.je_indent]
    mov qword [rdi + PyJsonEncoderObject.je_indent], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - ECF_SELF]
    mov rax, [rdi + PyJsonEncoderObject.je_key_sep]
    mov qword [rdi + PyJsonEncoderObject.je_key_sep], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - ECF_SELF]
    mov rax, [rdi + PyJsonEncoderObject.je_item_sep]
    mov qword [rdi + PyJsonEncoderObject.je_item_sep], 0
    XDECREF_V rax, rcx
    leave
    ret
END_FUNC encoder_clear_fields

;; encoder_clear_slot(rdi = PyJsonEncoderObject*) -> int (0)
DEF_FUNC_LOCAL encoder_clear_slot
    call encoder_clear_fields
    xor eax, eax
    leave
    ret
END_FUNC encoder_clear_slot

;; encoder_dealloc(rdi = PyJsonEncoderObject*) -> void
DEF_FUNC_LOCAL encoder_dealloc, 8       ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, rbx
    call encoder_clear_fields
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC encoder_dealloc

;; encoder_traverse(rdi = PyJsonEncoderObject*) -> void
DEF_FUNC_LOCAL encoder_traverse, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyJsonEncoderObject.je_markers]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyJsonEncoderObject.je_default]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyJsonEncoderObject.je_encoder]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyJsonEncoderObject.je_indent]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyJsonEncoderObject.je_key_sep]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyJsonEncoderObject.je_item_sep]
    VISIT_V rdi, rax
    pop rbx
    leave
    ret
END_FUNC encoder_traverse

;; enc_get_markers(rdi = self) -> Value
DEF_FUNC_LOCAL enc_get_markers
    mov rax, [rdi + PyJsonEncoderObject.je_markers]
    INCREF_V rax, rcx
    leave
    ret
END_FUNC enc_get_markers

;; enc_get_default(rdi = self) -> Value
DEF_FUNC_LOCAL enc_get_default
    mov rax, [rdi + PyJsonEncoderObject.je_default]
    INCREF_V rax, rcx
    leave
    ret
END_FUNC enc_get_default

;; enc_get_encoder(rdi = self) -> Value
DEF_FUNC_LOCAL enc_get_encoder
    mov rax, [rdi + PyJsonEncoderObject.je_encoder]
    INCREF_V rax, rcx
    leave
    ret
END_FUNC enc_get_encoder

;; enc_get_indent(rdi = self) -> Value
DEF_FUNC_LOCAL enc_get_indent
    mov rax, [rdi + PyJsonEncoderObject.je_indent]
    INCREF_V rax, rcx
    leave
    ret
END_FUNC enc_get_indent

;; enc_get_key_sep(rdi = self) -> Value
DEF_FUNC_LOCAL enc_get_key_sep
    mov rax, [rdi + PyJsonEncoderObject.je_key_sep]
    INCREF_V rax, rcx
    leave
    ret
END_FUNC enc_get_key_sep

;; enc_get_item_sep(rdi = self) -> Value
DEF_FUNC_LOCAL enc_get_item_sep
    mov rax, [rdi + PyJsonEncoderObject.je_item_sep]
    INCREF_V rax, rcx
    leave
    ret
END_FUNC enc_get_item_sep

;; enc_get_sort_keys(rdi = self) -> bool
DEF_FUNC_LOCAL enc_get_sort_keys
    lea rax, [rel bool_false]
    cmp qword [rdi + PyJsonEncoderObject.je_sort_keys], 0
    je .ret
    lea rax, [rel bool_true]
.ret:
    INCREF rax
    leave
    ret
END_FUNC enc_get_sort_keys

;; enc_get_skipkeys(rdi = self) -> bool
DEF_FUNC_LOCAL enc_get_skipkeys
    lea rax, [rel bool_false]
    cmp qword [rdi + PyJsonEncoderObject.je_skipkeys], 0
    je .ret
    lea rax, [rel bool_true]
.ret:
    INCREF rax
    leave
    ret
END_FUNC enc_get_skipkeys

;; ============================================================================
;; encoder_type_new(rdi = cls, rsi = args, rdx = nargs) -> PyJsonEncoderObject* or 0
;; make_encoder(markers, default, encoder, indent, key_separator,
;;              item_separator, sort_keys, skipkeys, allow_nan)
;; ============================================================================
ETN_ARGS  equ 8
ETN_SORT  equ 16
ETN_SKIP  equ 24
ETN_NAN   equ 32
ETN_FRAME equ 40                        ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL encoder_type_new, ETN_FRAME
    push rbx
    NO_KEYWORDS_RET "make_encoder() takes no keyword arguments", .fail
    cmp rdx, 9
    jne .bad_nargs
    mov [rbp - ETN_ARGS], rsi
    mov rbx, rsi

    ; arg 0: markers must be dict or None
    mov rdi, [rbx]
    LOAD_NONE rcx
    cmp rdi, rcx
    je .chk_seps
    V_TEST_PTR rdi, rax
    ja .bad_markers
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jz .bad_markers

.chk_seps:
    ; arg 4 (key_separator) and arg 5 (item_separator) must be str
    mov rdi, [rbx + ARG4]
    call je_is_str
    test eax, eax
    jz .bad_ksep
    mov rdi, [rbx + ARG5]
    call je_is_str
    test eax, eax
    jz .bad_isep

    ; arg 6 (sort_keys), arg 7 (skipkeys), arg 8 (allow_nan) -> bool
    mov rdi, [rbx + ARG6]
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - ETN_SORT], rax

    mov rdi, [rbx + ARG7]
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - ETN_SKIP], rax

    mov rdi, [rbx + ARG8]
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - ETN_NAN], rax

    ; Allocate PyJsonEncoderObject
    mov edi, PyJsonEncoderObject_size
    lea rsi, [rel json_encoder_type]
    call gc_alloc
    test rax, rax
    jz .fail

    mov rbx, [rbp - ETN_ARGS]
    mov rcx, [rbx]
    INCREF_V rcx, rdx
    mov [rax + PyJsonEncoderObject.je_markers], rcx
    mov rcx, [rbx + ARG1]
    INCREF_V rcx, rdx
    mov [rax + PyJsonEncoderObject.je_default], rcx
    mov rcx, [rbx + ARG2]
    INCREF_V rcx, rdx
    mov [rax + PyJsonEncoderObject.je_encoder], rcx
    mov rcx, [rbx + ARG3]
    INCREF_V rcx, rdx
    mov [rax + PyJsonEncoderObject.je_indent], rcx
    mov rcx, [rbx + ARG4]
    INCREF_V rcx, rdx
    mov [rax + PyJsonEncoderObject.je_key_sep], rcx
    mov rcx, [rbx + ARG5]
    INCREF_V rcx, rdx
    mov [rax + PyJsonEncoderObject.je_item_sep], rcx

    mov rcx, [rbp - ETN_SORT]
    mov [rax + PyJsonEncoderObject.je_sort_keys], rcx
    mov rcx, [rbp - ETN_SKIP]
    mov [rax + PyJsonEncoderObject.je_skipkeys], rcx
    mov rcx, [rbp - ETN_NAN]
    mov [rax + PyJsonEncoderObject.je_allow_nan], rcx

    ; Detect fast path when encoder is native encode_basestring(_ascii)
    mov qword [rax + PyJsonEncoderObject.je_fast_mode], 0
    mov rcx, [rbx + ARG2]
    V_TEST_PTR rcx, rdx
    ja .track
    extern builtin_func_type
    IS_OBJ_TYPE rcx, builtin_func_type
    jne .track
    mov r8, [rcx + PyBuiltinObject.func_ptr]
    CMP_SYM r8, json_encode_basestring_fn
    je .fast_utf8
    CMP_SYM r8, json_encode_basestring_ascii_fn
    jne .track
    mov qword [rax + PyJsonEncoderObject.je_fast_mode], 2
    jmp .track
.fast_utf8:
    mov qword [rax + PyJsonEncoderObject.je_fast_mode], 1

.track:
    mov rbx, rax
    mov rdi, rax
    call gc_track
    mov rax, rbx
    pop rbx
    leave
    ret

.bad_nargs:
    FAIL exc_TypeError_type, "make_encoder() takes exactly 9 arguments", .fail
.bad_markers:
    mov rdx, rdi
    CSTRING rsi, "make_encoder() argument 1 must be dict or None, not %T"
.bad_type:
    lea rdi, [rel exc_TypeError_type]
    call exc_format
    jmp .fail
.bad_ksep:
    mov edx, 5
    mov rcx, [rbx + ARG4]
    jmp .bad_sep
.bad_isep:
    mov edx, 6
    mov rcx, [rbx + ARG5]
.bad_sep:
    CSTRING rsi, "make_encoder() argument %d must be str, not %T"
    LOAD_NONE rax
    cmp rcx, rax
    jne .bad_type
    CSTRING rsi, "make_encoder() argument %d must be str, not None"
    jmp .bad_type
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC encoder_type_new

;; ============================================================================
;; enc_write_str(rdi = PyJsonEncoderObject*, rsi = JsonBuf*, rdx = str Value)
;;   -> int (0 ok, -1 error)
;; Encodes a str (exact or subclass) using fast path or self.encoder(s).
;; Fails: -1
;; ============================================================================
EWS_ENC   equ 8
EWS_BUF   equ 16
EWS_ARG   equ 24
EWS_RES   equ 32
EWS_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL enc_write_str, EWS_FRAME
    mov [rbp - EWS_ENC], rdi
    mov [rbp - EWS_BUF], rsi
    mov [rbp - EWS_ARG], rdx

    mov rax, [rdi + PyJsonEncoderObject.je_fast_mode]
    test rax, rax
    jz .slow
    ; Fast path: 1 = utf8, 2 = ascii
    dec eax
    mov rdi, rdx
    mov edx, eax
    call json_encode_str_into_buf
    leave
    ret

.slow:
    mov rdi, [rdi + PyJsonEncoderObject.je_encoder]
    lea rsi, [rbp - EWS_ARG]
    mov edx, 1
    call obj_call_n
    ERR_NULL .fail
    mov [rbp - EWS_RES], rax
    mov rdi, rax
    call je_is_str
    test eax, eax
    jz .not_str
    mov rax, [rbp - EWS_RES]
    mov rdi, [rbp - EWS_BUF]
    lea rsi, [rax + PyStrObject.data]
    mov rdx, [rax + PyStrObject.ob_size]
    call jbuf_append_bytes
    push rax
    sub rsp, 8
    mov rdi, [rbp - EWS_RES]
    call obj_decref
    add rsp, 8
    pop rax
    leave
    ret
.not_str:
    mov rax, [rbp - EWS_RES]
    DECREF_V rax, rcx
    FAIL exc_TypeError_type, "encoder() must return a string", .fail
.fail:
    mov rax, -1
    leave
    ret
END_FUNC enc_write_str

;; ============================================================================
;; enc_write_float(rdi = PyJsonEncoderObject*, rsi = JsonBuf*, rdx = float Value)
;;   -> int (0 ok, -1 error)
;; Encodes a float (exact or subclass), handling NaN/Infinity/-Infinity and
;; allow_nan.
;; Fails: -1
;; ============================================================================
EWF_ENC   equ 8
EWF_BUF   equ 16
EWF_VAL   equ 24
EWF_STR   equ 32
EWF_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL enc_write_float, EWF_FRAME
    mov [rbp - EWF_ENC], rdi
    mov [rbp - EWF_BUF], rsi
    mov [rbp - EWF_VAL], rdx

    ; Extract raw double into xmm0
    mov rdi, rdx
    V_TEST_PTR rdi, rcx
    ja .imm_f
    movq xmm0, [rdi + PyFloatObject.value]
    jmp .check_special
.imm_f:
    V_TO_F64 rdi
    movq xmm0, rdi

.check_special:
    ucomisd xmm0, xmm0
    jp .is_nan
    ucomisd xmm0, [rel je_pos_inf]
    je .is_inf
    ucomisd xmm0, [rel je_neg_inf]
    je .is_neginf

    ; Normal finite float: float_repr(Value)
    mov rdi, [rbp - EWF_VAL]
    call float_repr
    ERR_NULL .fail
    mov [rbp - EWF_STR], rax
    mov rdi, [rbp - EWF_BUF]
    lea rsi, [rax + PyStrObject.data]
    mov rdx, [rax + PyStrObject.ob_size]
    call jbuf_append_bytes
    push rax
    sub rsp, 8
    mov rdi, [rbp - EWF_STR]
    call obj_decref
    add rsp, 8
    pop rax
    leave
    ret

.is_nan:
    mov rcx, [rbp - EWF_ENC]
    cmp qword [rcx + PyJsonEncoderObject.je_allow_nan], 0
    je .bad_nan_nan
    lea rsi, [rel je_s_nan]
    mov edx, 3
    jmp .emit_const
.is_inf:
    mov rcx, [rbp - EWF_ENC]
    cmp qword [rcx + PyJsonEncoderObject.je_allow_nan], 0
    je .bad_nan_inf
    lea rsi, [rel je_s_inf]
    mov edx, 8
    jmp .emit_const
.is_neginf:
    mov rcx, [rbp - EWF_ENC]
    cmp qword [rcx + PyJsonEncoderObject.je_allow_nan], 0
    je .bad_nan_neginf
    lea rsi, [rel je_s_neginf]
    mov edx, 9
.emit_const:
    mov rdi, [rbp - EWF_BUF]
    call jbuf_append_bytes
    leave
    ret

.bad_nan_nan:
    FAIL exc_ValueError_type, "Out of range float values are not JSON compliant: nan", .fail
.bad_nan_inf:
    FAIL exc_ValueError_type, "Out of range float values are not JSON compliant: inf", .fail
.bad_nan_neginf:
    FAIL exc_ValueError_type, "Out of range float values are not JSON compliant: -inf", .fail
.fail:
    mov rax, -1
    leave
    ret
END_FUNC enc_write_float

;; ============================================================================
;; enc_marker_add(rdi = PyJsonEncoderObject*, rsi = obj Value)
;;   -> rax = marker key Value (owned, 0 if markers is None), edx = 1 ok / 0 err
;; Checks & inserts id(obj) into self.markers; raises ValueError on cycle.
;; ============================================================================
EMA_MK    equ 8
EMA_OBJ   equ 16
EMA_KEY   equ 24
EMA_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL enc_marker_add, EMA_FRAME
    mov rax, [rdi + PyJsonEncoderObject.je_markers]
    LOAD_NONE rcx
    cmp rax, rcx
    je .no_markers
    mov [rbp - EMA_MK], rax
    mov [rbp - EMA_OBJ], rsi

    ; key = int_from_i64(id(obj))
    mov rdi, rsi
    call val_from_i64
    mov [rbp - EMA_KEY], rax

    mov rdi, [rbp - EMA_MK]
    mov rsi, rax
    call dict_get
    ERR_DICT_GET .fail_key
    test rax, rax
    jnz .cycle

    mov rdi, [rbp - EMA_MK]
    mov rsi, [rbp - EMA_KEY]
    mov rdx, [rbp - EMA_OBJ]
    call dict_set
    ERR_M1 .fail_key
    mov rax, [rbp - EMA_KEY]
    mov edx, 1
    leave
    ret

.no_markers:
    xor eax, eax
    mov edx, 1
    leave
    ret
.cycle:
    DECREF_V rax, rcx
    mov rax, [rbp - EMA_KEY]
    DECREF_V rax, rcx
    FAIL exc_ValueError_type, "Circular reference detected", .fail
.fail_key:
    mov rax, [rbp - EMA_KEY]
    DECREF_V rax, rcx
.fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC enc_marker_add

;; ============================================================================
;; enc_marker_del(rdi = PyJsonEncoderObject*, rsi = marker key Value or 0) -> void
;; Removes marker key from self.markers and DECREFs key.
;; ============================================================================
EMD_KEY   equ 8
EMD_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL enc_marker_del, EMD_FRAME
    test rsi, rsi
    jz .done
    mov [rbp - EMD_KEY], rsi
    mov rdi, [rdi + PyJsonEncoderObject.je_markers]
    call dict_del_opt                   ; err: best-effort cleanup on unwind
    mov rax, [rbp - EMD_KEY]
    DECREF_V rax, rcx
.done:
    leave
    ret
END_FUNC enc_marker_del

;; ============================================================================
;; enc_write_obj(rdi = PyJsonEncoderObject*, rsi = JsonBuf*, rdx = obj Value)
;;   -> int (0 ok, -1 error)
;; Recursive JSON serializer matching CPython's encoder_listencode_obj.
;; Fails: -1
;; ============================================================================
EWO_ENC   equ 8
EWO_BUF   equ 16
EWO_OBJ   equ 24
EWO_STR   equ 32
EWO_KEY   equ 40
EWO_NEW   equ 48
EWO_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL enc_write_obj, EWO_FRAME
    mov [rbp - EWO_ENC], rdi
    mov [rbp - EWO_BUF], rsi
    mov [rbp - EWO_OBJ], rdx

    ; Check None, True, False first (exact pointer identity)
    LOAD_NONE rax
    cmp rdx, rax
    je .do_null
    CMP_SYM rdx, bool_true
    je .do_true
    CMP_SYM rdx, bool_false
    je .do_false

    ; Classify immediate Values (smallint / float) vs heap pointers
    V_TEST_PTR rdx, rax
    ja .is_imm

    ; Heap pointer: classify via ob_type flags
    mov rax, [rdx + PyObject.ob_type]
    mov rcx, [rax + PyTypeObject.tp_flags]

    test rcx, TYPE_FLAG_STR_SUBCLASS
    jnz .do_str
    test rcx, TYPE_FLAG_INT_SUBCLASS
    jnz .do_int
    test rcx, TYPE_FLAG_FLOAT_SUBCLASS
    jnz .do_float
    test rcx, TYPE_FLAG_LIST_SUBCLASS
    jnz .do_list
    test rcx, TYPE_FLAG_TUPLE_SUBCLASS
    jnz .do_tuple
    test rcx, TYPE_FLAG_DICT_SUBCLASS
    jnz .do_dict

    ; Fallback: self.default(obj) with circular reference check + recursion guard
    jmp .do_default

.is_imm:
    ; Distinguish immediate float vs immediate int
    V_IS_INT rdx, rcx
    jae .do_int
    V_IS_FLOAT rdx, rcx
    jb .do_float
    jmp .do_default

.do_null:
    mov rdi, rsi
    lea rsi, [rel je_s_null]
    mov edx, 4
    call jbuf_append_bytes
    leave
    ret
.do_true:
    mov rdi, rsi
    lea rsi, [rel je_s_true]
    mov edx, 4
    call jbuf_append_bytes
    leave
    ret
.do_false:
    mov rdi, rsi
    lea rsi, [rel je_s_false]
    mov edx, 5
    call jbuf_append_bytes
    leave
    ret

.do_str:
    call enc_write_str
    ERR_M1 .fail
    xor eax, eax
    leave
    ret

.do_int:
    mov rdi, [rbp - EWO_OBJ]
    call int_repr
    ERR_NULL .fail
    mov [rbp - EWO_STR], rax
    mov rdi, [rbp - EWO_BUF]
    lea rsi, [rax + PyStrObject.data]
    mov rdx, [rax + PyStrObject.ob_size]
    call jbuf_append_bytes
    push rax
    sub rsp, 8
    mov rdi, [rbp - EWO_STR]
    call obj_decref
    add rsp, 8
    pop rax
    leave
    ret

.do_float:
    call enc_write_float
    ERR_M1 .fail
    xor eax, eax
    leave
    ret

.do_list:
    xor ecx, ecx
    call enc_write_seq
    ERR_M1 .fail
    xor eax, eax
    leave
    ret

.do_tuple:
    mov ecx, 1
    call enc_write_seq
    ERR_M1 .fail
    xor eax, eax
    leave
    ret

.do_dict:
    call enc_write_dict
    ERR_M1 .fail
    xor eax, eax
    leave
    ret

.do_default:
    ; Recursion guard
    mov rax, [gs:ThreadState.c_recursion_depth]
    mov rcx, [gs:ThreadState.interp]
    cmp rax, [rcx + InterpState.recursion_limit]
    jge .rec_err
    inc qword [gs:ThreadState.c_recursion_depth]

    mov rdi, [rbp - EWO_ENC]
    mov rsi, [rbp - EWO_OBJ]
    call enc_marker_add
    test edx, edx
    jz .def_dec_depth
    mov [rbp - EWO_KEY], rax

    mov rdi, [rbp - EWO_ENC]
    mov rdi, [rdi + PyJsonEncoderObject.je_default]
    lea rsi, [rbp - EWO_OBJ]
    mov edx, 1
    call obj_call_n                     ; err: checked via test rax, rax below
    ERR_NULL .def_fail_mk
    mov [rbp - EWO_NEW], rax

    mov rdi, [rbp - EWO_ENC]
    mov rsi, [rbp - EWO_BUF]
    mov rdx, rax
    call enc_write_obj                  ; err: returned after marker cleanup & decref
    push rax
    sub rsp, 8
    mov rax, [rbp - EWO_NEW]
    DECREF_V rax, rcx
    mov rdi, [rbp - EWO_ENC]
    mov rsi, [rbp - EWO_KEY]
    call enc_marker_del
    dec qword [gs:ThreadState.c_recursion_depth]
    add rsp, 8
    pop rax
    leave
    ret

.def_fail_mk:
    mov rdi, [rbp - EWO_ENC]
    mov rsi, [rbp - EWO_KEY]
    call enc_marker_del
.def_dec_depth:
    dec qword [gs:ThreadState.c_recursion_depth]
    jmp .fail
.rec_err:
    FAIL exc_RecursionError_type, "maximum recursion depth exceeded while encoding a JSON object", .fail
.fail:
    mov rax, -1
    leave
    ret
END_FUNC enc_write_obj

;; ============================================================================
;; enc_write_seq(rdi = encoder, rsi = buf, rdx = list/tuple, ecx = is_tuple)
;;   -> int (0 ok, -1 error)
;; Fails: -1
;; ============================================================================
EWSQ_ENC   equ 8
EWSQ_BUF   equ 16
EWSQ_SEQ   equ 24
EWSQ_TUP   equ 32
EWSQ_KEY   equ 40
EWSQ_IDX   equ 48
EWSQ_LEN   equ 56
EWSQ_ITEM  equ 64
EWSQ_FRAME equ 64                       ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL enc_write_seq, EWSQ_FRAME
    mov [rbp - EWSQ_ENC], rdi
    mov [rbp - EWSQ_BUF], rsi
    mov [rbp - EWSQ_SEQ], rdx
    mov [rbp - EWSQ_TUP], rcx

    ; Check empty fast path
    test ecx, ecx
    jnz .tup_len
    mov rax, [rdx + PyListObject.ob_size]
    jmp .have_len
.tup_len:
    mov rax, [rdx + PyTupleObject.ob_size]
.have_len:
    test rax, rax
    jnz .non_empty
    mov rdi, rsi
    lea rsi, [rel je_s_empty_list]
    mov edx, 2
    call jbuf_append_bytes
    leave
    ret

.non_empty:
    mov [rbp - EWSQ_LEN], rax
    mov rax, [gs:ThreadState.c_recursion_depth]
    mov rcx, [gs:ThreadState.interp]
    cmp rax, [rcx + InterpState.recursion_limit]
    jge .rec_err
    inc qword [gs:ThreadState.c_recursion_depth]

    mov rdi, [rbp - EWSQ_ENC]
    mov rsi, [rbp - EWSQ_SEQ]
    call enc_marker_add
    test edx, edx
    jz .dec_depth
    mov [rbp - EWSQ_KEY], rax

    mov rdi, [rbp - EWSQ_BUF]
    lea rsi, [rel je_s_lbrack]
    mov edx, 1
    call jbuf_append_bytes
    test rax, rax
    js .fail_mk

    mov qword [rbp - EWSQ_IDX], 0
.loop:
    mov rcx, [rbp - EWSQ_IDX]
    mov rdx, [rbp - EWSQ_SEQ]
    cmp qword [rbp - EWSQ_TUP], 0
    jne .read_tup
    cmp rcx, [rdx + PyListObject.ob_size]
    jae .close
    mov r8, [rdx + PyListObject.ob_item]
    jmp .got_item
.read_tup:
    cmp rcx, [rdx + PyTupleObject.ob_size]
    jae .close
    mov r8, [rdx + PyTupleObject.ob_item]
.got_item:
    mov rax, [r8 + rcx*8]
    INCREF_V rax, r9
    mov [rbp - EWSQ_ITEM], rax

    ; Emit item_separator before element 1..n-1
    test rcx, rcx
    jz .write_elem
    mov r8, [rbp - EWSQ_ENC]
    mov r8, [r8 + PyJsonEncoderObject.je_item_sep]
    mov rdi, [rbp - EWSQ_BUF]
    lea rsi, [r8 + PyStrObject.data]
    mov rdx, [r8 + PyStrObject.ob_size]
    call jbuf_append_bytes
    test rax, rax
    js .fail_item

.write_elem:
    mov rdi, [rbp - EWSQ_ENC]
    mov rsi, [rbp - EWSQ_BUF]
    mov rdx, [rbp - EWSQ_ITEM]
    call enc_write_obj                  ; err: checked via test rax, rax after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - EWSQ_ITEM]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    test rax, rax
    js .fail_mk

    inc qword [rbp - EWSQ_IDX]
    jmp .loop

.close:
    mov rdi, [rbp - EWSQ_BUF]
    lea rsi, [rel je_s_rbrack]
    mov edx, 1
    call jbuf_append_bytes
    test rax, rax
    js .fail_mk

    mov rdi, [rbp - EWSQ_ENC]
    mov rsi, [rbp - EWSQ_KEY]
    call enc_marker_del
    dec qword [gs:ThreadState.c_recursion_depth]
    xor eax, eax
    leave
    ret

.fail_item:
    mov rax, [rbp - EWSQ_ITEM]
    DECREF_V rax, rcx
.fail_mk:
    mov rdi, [rbp - EWSQ_ENC]
    mov rsi, [rbp - EWSQ_KEY]
    call enc_marker_del
.dec_depth:
    dec qword [gs:ThreadState.c_recursion_depth]
    jmp .fail
.rec_err:
    FAIL exc_RecursionError_type, "maximum recursion depth exceeded while encoding a JSON object", .fail
.fail:
    mov rax, -1
    leave
    ret
END_FUNC enc_write_seq

;; ============================================================================
;; enc_write_dict_key(rdi = encoder, rsi = buf, rdx = key Value)
;;   -> eax = 1 written, 0 skipped (skipkeys), -1 error
;; Encodes a JSON object key (str, bool, int, float, None).
;; Fails: -1
;; ============================================================================
EWK_ENC   equ 8
EWK_BUF   equ 16
EWK_KEY   equ 24
EWK_STR   equ 32
EWK_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL enc_write_dict_key, EWK_FRAME
    mov [rbp - EWK_ENC], rdi
    mov [rbp - EWK_BUF], rsi
    mov [rbp - EWK_KEY], rdx

    ; str (most common)
    mov rdi, rdx
    call je_is_str
    test eax, eax
    jz .not_str
    mov rdi, [rbp - EWK_ENC]
    mov rsi, [rbp - EWK_BUF]
    mov rdx, [rbp - EWK_KEY]
    call enc_write_str
    ERR_M1 .fail
    mov eax, 1
    leave
    ret

.not_str:
    mov rdx, [rbp - EWK_KEY]
    CMP_SYM rdx, bool_true
    je .k_true
    CMP_SYM rdx, bool_false
    je .k_false
    LOAD_NONE rax
    cmp rdx, rax
    je .k_null

    V_TEST_PTR rdx, rax
    ja .k_imm
    mov rax, [rdx + PyObject.ob_type]
    mov rcx, [rax + PyTypeObject.tp_flags]
    test rcx, TYPE_FLAG_INT_SUBCLASS
    jnz .k_int
    test rcx, TYPE_FLAG_FLOAT_SUBCLASS
    jnz .k_float
    jmp .bad_key

.k_imm:
    V_IS_INT rdx, rcx
    jae .k_int
    V_IS_FLOAT rdx, rcx
    jb .k_float
    jmp .bad_key

.k_true:
    mov rdi, [rbp - EWK_BUF]
    lea rsi, [rel je_s_qtrue]
    mov edx, 6
    call jbuf_append_bytes
    test rax, rax
    js .fail
    mov eax, 1
    leave
    ret
.k_false:
    mov rdi, [rbp - EWK_BUF]
    lea rsi, [rel je_s_qfalse]
    mov edx, 7
    call jbuf_append_bytes
    test rax, rax
    js .fail
    mov eax, 1
    leave
    ret
.k_null:
    mov rdi, [rbp - EWK_BUF]
    lea rsi, [rel je_s_qnull]
    mov edx, 6
    call jbuf_append_bytes
    test rax, rax
    js .fail
    mov eax, 1
    leave
    ret

.k_int:
    mov rdi, [rbp - EWK_BUF]
    lea rsi, [rel je_s_quote]
    mov edx, 1
    call jbuf_append_bytes
    test rax, rax
    js .fail
    mov rdi, [rbp - EWK_KEY]
    call int_repr
    ERR_NULL .fail
    mov [rbp - EWK_STR], rax
    mov rdi, [rbp - EWK_BUF]
    lea rsi, [rax + PyStrObject.data]
    mov rdx, [rax + PyStrObject.ob_size]
    call jbuf_append_bytes
    push rax
    sub rsp, 8
    mov rdi, [rbp - EWK_STR]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    js .fail
    mov rdi, [rbp - EWK_BUF]
    lea rsi, [rel je_s_quote]
    mov edx, 1
    call jbuf_append_bytes
    test rax, rax
    js .fail
    mov eax, 1
    leave
    ret

.k_float:
    mov rdi, [rbp - EWK_BUF]
    lea rsi, [rel je_s_quote]
    mov edx, 1
    call jbuf_append_bytes
    test rax, rax
    js .fail
    mov rdi, [rbp - EWK_ENC]
    mov rsi, [rbp - EWK_BUF]
    mov rdx, [rbp - EWK_KEY]
    call enc_write_float
    ERR_M1 .fail
    mov rdi, [rbp - EWK_BUF]
    lea rsi, [rel je_s_quote]
    mov edx, 1
    call jbuf_append_bytes
    test rax, rax
    js .fail
    mov eax, 1
    leave
    ret

.bad_key:
    mov rcx, [rbp - EWK_ENC]
    cmp qword [rcx + PyJsonEncoderObject.je_skipkeys], 0
    je .type_err
    xor eax, eax                        ; skipped
    leave
    ret
.type_err:
    mov rax, [rbp - EWK_KEY]
    V_TEST_PTR rax, rcx
    ja .type_err_generic
    mov rsi, [rax + PyObject.ob_type]
    lea rdi, [rel je_err_bad_key_tpl]
    call set_type_error_with_typename
    jmp .fail
.type_err_generic:
    FAIL exc_TypeError_type, "keys must be str, int, float, bool or None", .fail
.fail:
    mov rax, -1
    leave
    ret
END_FUNC enc_write_dict_key

;; ============================================================================
;; enc_collect_dict_items(rdi = dict, esi = sort_keys) -> PyListObject* of (k,v) or 0
;; Snapshots dict items (using dct.items() for subclasses or direct entries for
;; exact dict) and sorts by key if sort_keys != 0.
;; Fails: 0
;; ============================================================================
ECD_DCT   equ 8
ECD_SORT  equ 16
ECD_LIST  equ 24
ECD_TUP   equ 32
ECD_STR   equ 40
ECD_METH  equ 48
ECD_ITER  equ 56
ECD_IDX   equ 64
ECD_CAP   equ 72
ECD_FRAME equ 80                        ; + 0 pushes = 80, 16-aligned
DEF_FUNC_LOCAL enc_collect_dict_items, ECD_FRAME
    mov [rbp - ECD_DCT], rdi
    mov [rbp - ECD_SORT], rsi

    xor edi, edi
    call list_new
    mov [rbp - ECD_LIST], rax

    ; An exact dict's entries, or what a subclass's items() gives
    mov rdi, [rbp - ECD_DCT]
    IS_OBJ_TYPE rdi, dict_type
    jne .sub_items

    mov rax, [rdi + PyDictObject.capacity]
    mov [rbp - ECD_CAP], rax
    mov qword [rbp - ECD_IDX], 0
.d_loop:
    mov rcx, [rbp - ECD_IDX]
    cmp rcx, [rbp - ECD_CAP]
    jae .maybe_sort
    mov rdx, [rbp - ECD_DCT]
    mov rdx, [rdx + PyDictObject.entries]
    imul r8, rcx, DICT_ENTRY_SIZE
    add rdx, r8
    ENTRY_CLASSIFY rdx, .d_next, .d_next

    ; Build 2-tuple (key, val)
    push rdx
    sub rsp, 8
    mov edi, 2
    call tuple_new
    add rsp, 8
    pop rdx
    mov [rbp - ECD_TUP], rax
    mov r8, [rax + PyTupleObject.ob_item]
    mov r9, [rdx + DictEntry.key]
    INCREF_V r9, r10
    mov [r8], r9
    mov r9, [rdx + DictEntry.value]
    INCREF_V r9, r10
    mov [r8 + 8], r9

    mov rdi, [rbp - ECD_LIST]
    mov rsi, rax
    call list_append                    ; err: checked via ERR_M1 after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - ECD_TUP]
    call obj_decref
    add rsp, 8
    pop rax
    ERR_M1 .fail_list

.d_next:
    inc qword [rbp - ECD_IDX]
    jmp .d_loop

.sub_items:
    ; Call dct.items() and collect into ECD_LIST
    lea rdi, [rel je_n_items]
    call str_from_cstr_heap
    mov [rbp - ECD_STR], rax
    mov rdi, [rbp - ECD_DCT]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    push rax
    sub rsp, 8
    mov rdi, [rbp - ECD_STR]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .fail_list
    mov [rbp - ECD_METH], rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call obj_call_n                     ; err: checked via test rax, rax after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - ECD_METH]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .fail_list
    mov [rbp - ECD_TUP], rax
    mov rdi, rax
    call get_iterator
    ERR_NULL .not_iterable
    push rax
    sub rsp, 8
    mov rax, [rbp - ECD_TUP]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    mov [rbp - ECD_ITER], rax
.it_loop:
    mov rdi, [rbp - ECD_ITER]
    call call_iternext                  ; err: checked via current_exception at .it_done
    test rax, rax
    jz .it_done
    mov [rbp - ECD_TUP], rax
    mov rdi, [rbp - ECD_LIST]
    mov rsi, rax
    call list_append                    ; err: checked via ERR_M1 after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - ECD_TUP]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    ERR_M1 .fail_iter
    jmp .it_loop
.it_done:
    mov rax, [rbp - ECD_ITER]
    DECREF_V rax, rcx
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail_list

.maybe_sort:
    cmp qword [rbp - ECD_SORT], 0
    je .done
    ; Sort pairs by key: call list.sort(key=...) -> simpler: build (k, i, v) or
    ; sort tuples directly via list.sort() (note: dict keys are unique, so
    ; tuple (k, v) comparison only ever compares keys — exact CPython behavior!)
    lea rdi, [rel je_n_sort]
    call str_from_cstr_heap
    mov [rbp - ECD_STR], rax
    mov rdi, [rbp - ECD_LIST]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    push rax
    sub rsp, 8
    mov rdi, [rbp - ECD_STR]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .fail_list
    mov [rbp - ECD_METH], rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call obj_call_n                     ; err: checked via test rax, rax after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - ECD_METH]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .fail_list
    DECREF_V rax, rcx

.done:
    mov rax, [rbp - ECD_LIST]
    leave
    ret
.not_iterable:
    mov rdi, [gs:ThreadState.current_exception]
    lea rsi, [rel exc_TypeError_type]
    call exc_isinstance         ; err: none, the second is a type
    test eax, eax
    jz .drop_items
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "%T.items() returned a non-iterable (type %T)"
    mov rdx, [rbp - ECD_DCT]
    mov rcx, [rbp - ECD_TUP]
    call exc_format
.drop_items:
    mov rax, [rbp - ECD_TUP]
    DECREF_V rax, rcx
    jmp .fail_list
.fail_iter:
    mov rax, [rbp - ECD_ITER]
    DECREF_V rax, rcx
.fail_list:
    mov rdi, [rbp - ECD_LIST]
    call obj_decref
    RET_NULL
    leave
    ret
END_FUNC enc_collect_dict_items

;; ============================================================================
;; enc_write_dict(rdi = encoder, rsi = buf, rdx = dict Value) -> int (0 or -1)
;; Fails: -1
;; ============================================================================
EWD_ENC   equ 8
EWD_BUF   equ 16
EWD_DCT   equ 24
EWD_MK    equ 32
EWD_ITEMS equ 40
EWD_IDX   equ 48
EWD_FIRST equ 56
EWD_PAIR  equ 64
EWD_VAL   equ 72
EWD_FRAME equ 80                        ; + 0 pushes = 80, 16-aligned
DEF_FUNC_LOCAL enc_write_dict, EWD_FRAME
    mov [rbp - EWD_ENC], rdi
    mov [rbp - EWD_BUF], rsi
    mov [rbp - EWD_DCT], rdx

    ; Empty, whatever the items() of a subclass would say
    cmp qword [rdx + PyDictObject.ob_size], 0
    jne .non_empty
    mov rdi, rsi
    lea rsi, [rel je_s_empty_dict]
    mov edx, 2
    call jbuf_append_bytes
    leave
    ret

.non_empty:
    mov rax, [gs:ThreadState.c_recursion_depth]
    mov rcx, [gs:ThreadState.interp]
    cmp rax, [rcx + InterpState.recursion_limit]
    jge .rec_err
    inc qword [gs:ThreadState.c_recursion_depth]

    mov rdi, [rbp - EWD_ENC]
    mov rsi, [rbp - EWD_DCT]
    call enc_marker_add
    test edx, edx
    jz .dec_depth
    mov [rbp - EWD_MK], rax

    mov rdi, [rbp - EWD_DCT]
    mov rsi, [rbp - EWD_ENC]
    mov rsi, [rsi + PyJsonEncoderObject.je_sort_keys]
    call enc_collect_dict_items
    ERR_NULL .fail_mk
    mov [rbp - EWD_ITEMS], rax

    mov rdi, [rbp - EWD_BUF]
    lea rsi, [rel je_s_lbrace]
    mov edx, 1
    call jbuf_append_bytes
    test rax, rax
    js .fail_items

    mov qword [rbp - EWD_IDX], 0
    mov qword [rbp - EWD_FIRST], 1
.loop:
    mov rcx, [rbp - EWD_IDX]
    mov rax, [rbp - EWD_ITEMS]
    cmp rcx, [rax + PyListObject.ob_size]
    jae .close
    mov r8, [rax + PyListObject.ob_item]
    mov r9, [r8 + rcx*8]                ; (key, val) tuple
    V_TEST_PTR r9, r8
    ja .bad_pair
    mov r8, [r9 + PyObject.ob_type]
    test qword [r8 + PyTypeObject.tp_flags], TYPE_FLAG_TUPLE_SUBCLASS
    jz .bad_pair
    cmp qword [r9 + PyTupleObject.ob_size], 2
    jne .bad_pair
    mov [rbp - EWD_PAIR], r9
    mov r8, [r9 + PyTupleObject.ob_item]
    mov rdx, [r8]                       ; key
    mov r10, [r8 + 8]                   ; val
    mov [rbp - EWD_VAL], r10

    ; Save buf len before writing separator in case key is skipped
    mov r8, [rbp - EWD_BUF]
    mov r11, [r8 + JsonBuf.len]
    push r11
    sub rsp, 8

    cmp qword [rbp - EWD_FIRST], 0
    jne .write_key
    mov r8, [rbp - EWD_ENC]
    mov r8, [r8 + PyJsonEncoderObject.je_item_sep]
    mov rdi, [rbp - EWD_BUF]
    lea rsi, [r8 + PyStrObject.data]
    mov rdx, [r8 + PyStrObject.ob_size]
    call jbuf_append_bytes
    test rax, rax
    js .fail_pop

.write_key:
    mov r9, [rbp - EWD_PAIR]
    mov r8, [r9 + PyTupleObject.ob_item]
    mov rdx, [r8]
    mov rdi, [rbp - EWD_ENC]
    mov rsi, [rbp - EWD_BUF]
    call enc_write_dict_key             ; err: checked via eax < 0 after stack restore
    add rsp, 8
    pop r11
    test eax, eax
    js .fail_items
    jz .skipped

    mov qword [rbp - EWD_FIRST], 0
    ; key_separator
    mov r8, [rbp - EWD_ENC]
    mov r8, [r8 + PyJsonEncoderObject.je_key_sep]
    mov rdi, [rbp - EWD_BUF]
    lea rsi, [r8 + PyStrObject.data]
    mov rdx, [r8 + PyStrObject.ob_size]
    call jbuf_append_bytes
    test rax, rax
    js .fail_items

    ; value
    mov rdi, [rbp - EWD_ENC]
    mov rsi, [rbp - EWD_BUF]
    mov rdx, [rbp - EWD_VAL]
    call enc_write_obj
    ERR_M1 .fail_items
    jmp .next

.skipped:
    ; Roll back any item_separator we optimistically emitted
    mov r8, [rbp - EWD_BUF]
    mov [r8 + JsonBuf.len], r11
.next:
    inc qword [rbp - EWD_IDX]
    jmp .loop

.close:
    mov rdi, [rbp - EWD_BUF]
    lea rsi, [rel je_s_rbrace]
    mov edx, 1
    call jbuf_append_bytes
    test rax, rax
    js .fail_items

    mov rdi, [rbp - EWD_ITEMS]
    call obj_decref
    mov rdi, [rbp - EWD_ENC]
    mov rsi, [rbp - EWD_MK]
    call enc_marker_del
    dec qword [gs:ThreadState.c_recursion_depth]
    xor eax, eax
    leave
    ret

.bad_pair:
    FAIL exc_ValueError_type, "items must return 2-tuples", .fail_items
.fail_pop:
    add rsp, 16
.fail_items:
    mov rdi, [rbp - EWD_ITEMS]
    call obj_decref
.fail_mk:
    mov rdi, [rbp - EWD_ENC]
    mov rsi, [rbp - EWD_MK]
    call enc_marker_del
.dec_depth:
    dec qword [gs:ThreadState.c_recursion_depth]
    jmp .fail
.rec_err:
    FAIL exc_RecursionError_type, "maximum recursion depth exceeded while encoding a JSON object", .fail
.fail:
    mov rax, -1
    leave
    ret
END_FUNC enc_write_dict

;; ============================================================================
;; encoder_call(rdi = PyJsonEncoderObject*, rsi = args, rdx = nargs)
;;   -> PyListObject* containing [encoded_str] or 0
;; _iterencode(obj, _current_indent_level=0)
;; ============================================================================
ECC_SELF  equ 8
ECC_ARGS  equ 16
ECC_KW1   equ 24                        ; _current_indent_level (out[1])
ECC_KW0   equ 32                        ; obj (out[0], lowest addr)
ECC_BUF   equ 56                        ; 24-byte JsonBuf at [rbp-56..rbp-33]
ECC_STR   equ 64
ECC_LIST  equ 72
ECC_FRAME equ 80                        ; + 0 pushes = 80, 16-aligned
DEF_FUNC_LOCAL encoder_call, ECC_FRAME
    mov [rbp - ECC_SELF], rdi
    mov [rbp - ECC_ARGS], rsi
    mov qword [rbp - ECC_KW0], 0
    mov qword [rbp - ECC_KW1], 0

    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rel je_call_kwnames]
    lea rcx, [rbp - ECC_KW0]
    lea r8, [rel je_n_iterencode]
    call math_bind_kw_named
    ERR_M1 .fail
    cmp rax, 2
    ja .too_many
    mov r8, [rbp - ECC_ARGS]
    xor ecx, ecx
.fill:
    cmp rcx, rax
    jae .chk_args
    cmp qword [rbp - ECC_KW0 + rcx*8], 0
    jne .dup
    mov rdx, [r8 + rcx*8]
    mov [rbp - ECC_KW0 + rcx*8], rdx
    inc rcx
    jmp .fill

.chk_args:
    cmp qword [rbp - ECC_KW0], 0
    je .missing
    ; Validate _current_indent_level is an int if provided
    mov rdi, [rbp - ECC_KW1]
    test rdi, rdi
    jz .run
    call obj_as_index                   ; err: checked via current_exception below
    cmp rax, -1
    jne .run
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail

.run:
    lea rdi, [rbp - ECC_BUF]
    mov esi, 256
    call jbuf_init
    test rax, rax
    js .fail

    mov rdi, [rbp - ECC_SELF]
    lea rsi, [rbp - ECC_BUF]
    mov rdx, [rbp - ECC_KW0]
    call enc_write_obj
    ERR_M1 .fail_buf

    mov rdi, [rbp - ECC_BUF + JsonBuf.data]
    mov rsi, [rbp - ECC_BUF + JsonBuf.len]
    call str_new_heap
    mov [rbp - ECC_STR], rax
    mov rdi, [rbp - ECC_BUF + JsonBuf.data]
    call ap_free

    ; Wrap single string in 1-element list (matches CPython's encoder_call)
    mov edi, 1
    call list_new
    mov [rbp - ECC_LIST], rax
    mov rdi, rax
    mov rsi, [rbp - ECC_STR]
    call list_append                    ; err: checked via ERR_M1 after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - ECC_STR]
    call obj_decref
    add rsp, 8
    pop rax
    ERR_M1 .fail_list

    mov rax, [rbp - ECC_LIST]
    leave
    ret

.fail_list:
    mov rdi, [rbp - ECC_LIST]
    call obj_decref
    jmp .fail
.fail_buf:
    mov rdi, [rbp - ECC_BUF + JsonBuf.data]
    call ap_free
    jmp .fail
.too_many:
    FAIL exc_TypeError_type, "_iterencode() takes at most 2 arguments", .fail
.dup:
    FAIL exc_TypeError_type, "_iterencode() got multiple values for argument", .fail
.missing:
    FAIL exc_TypeError_type, "_iterencode() missing required argument 'obj'", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC encoder_call

;; ============================================================================
;; je_add_ro_getset(rdi = dict, rsi = name cstr, rdx = getter fn, rcx = owner) -> void
;; ============================================================================
JGS_DICT  equ 8
JGS_GET   equ 16
JGS_OWN   equ 24
JGS_KEY   equ 32
JGS_VAL   equ 40
JGS_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL je_add_ro_getset, JGS_FRAME
    mov [rbp - JGS_DICT], rdi
    mov [rbp - JGS_GET], rdx
    mov [rbp - JGS_OWN], rcx
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - JGS_KEY], rax
    mov rdi, [rbp - JGS_GET]
    xor esi, esi
    mov rdx, rax
    call getset_descr_new
    mov [rbp - JGS_VAL], rax
    mov rcx, [rbp - JGS_OWN]
    mov [rax + PyGetSetDescrObject.gs_owner], rcx
    mov rdi, [rbp - JGS_DICT]
    mov rsi, [rbp - JGS_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - JGS_KEY]
    call obj_decref
    mov rdi, [rbp - JGS_VAL]
    call obj_decref
    leave
    ret
END_FUNC je_add_ro_getset

;; ============================================================================
;; json_encoder_init_type() -> void
;; Populates json_encoder_type.tp_dict once during json_module_create.
;; ============================================================================
global json_encoder_init_type
DEF_FUNC json_encoder_init_type, 8      ; + 1 push = 16, 16-aligned
    push rbx
    call dict_new
    mov rbx, rax

    lea rcx, [rel json_encoder_type]
    mov rdi, rbx
    lea rsi, [rel je_a_markers]
    lea rdx, [rel enc_get_markers]
    call je_add_ro_getset

    lea rcx, [rel json_encoder_type]
    mov rdi, rbx
    lea rsi, [rel je_a_default]
    lea rdx, [rel enc_get_default]
    call je_add_ro_getset

    lea rcx, [rel json_encoder_type]
    mov rdi, rbx
    lea rsi, [rel je_a_encoder]
    lea rdx, [rel enc_get_encoder]
    call je_add_ro_getset

    lea rcx, [rel json_encoder_type]
    mov rdi, rbx
    lea rsi, [rel je_a_indent]
    lea rdx, [rel enc_get_indent]
    call je_add_ro_getset

    lea rcx, [rel json_encoder_type]
    mov rdi, rbx
    lea rsi, [rel je_a_key_sep]
    lea rdx, [rel enc_get_key_sep]
    call je_add_ro_getset

    lea rcx, [rel json_encoder_type]
    mov rdi, rbx
    lea rsi, [rel je_a_item_sep]
    lea rdx, [rel enc_get_item_sep]
    call je_add_ro_getset

    lea rcx, [rel json_encoder_type]
    mov rdi, rbx
    lea rsi, [rel je_a_sort_keys]
    lea rdx, [rel enc_get_sort_keys]
    call je_add_ro_getset

    lea rcx, [rel json_encoder_type]
    mov rdi, rbx
    lea rsi, [rel je_a_skipkeys]
    lea rdx, [rel enc_get_skipkeys]
    call je_add_ro_getset

    lea rax, [rel json_encoder_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    pop rbx
    leave
    ret
END_FUNC json_encoder_init_type

section .data
align 8
global json_encoder_type
json_encoder_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq je_tp_name                       ; tp_name
    dq PyJsonEncoderObject_size         ; tp_basicsize
    dq encoder_dealloc                  ; tp_dealloc
    dq 0                                ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq encoder_call                     ; tp_call
    dq instance_getattr                 ; tp_getattr
    dq instance_setattr                 ; tp_setattr
    dq 0                                ; tp_richcompare
    dq 0                                ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init
    dq encoder_type_new                 ; tp_new
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict (set in json_encoder_init_type)
    dq 0                                ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_MRO_HAS_DATA_DESCR ; tp_flags
    dq 0                                ; tp_bases
    dq encoder_traverse                 ; tp_traverse
    dq encoder_clear_slot               ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .rodata
align 8
je_pos_inf:     dq 0x7FF0000000000000
je_neg_inf:     dq 0xFFF0000000000000

je_hex_digits:  db "0123456789abcdef"
je_tp_name:     db "_json.Encoder", 0
je_n_iterencode: db "_iterencode", 0
je_n_items:     db "items", 0
je_n_sort:      db "sort", 0

je_a_markers:   db "markers", 0
je_a_default:   db "default", 0
je_a_encoder:   db "encoder", 0
je_a_indent:    db "indent", 0
je_a_key_sep:   db "key_separator", 0
je_a_item_sep:  db "item_separator", 0
je_a_sort_keys: db "sort_keys", 0
je_a_skipkeys:  db "skipkeys", 0

je_kw_obj:      db "obj", 0
je_kw_indent:   db "_current_indent_level", 0

je_s_esc_quote: db '\"'
je_s_esc_bs:    db '\\'
je_s_esc_b:     db '\b'
je_s_esc_f:     db '\f'
je_s_esc_n:     db '\n'
je_s_esc_r:     db '\r'
je_s_esc_t:     db '\t'
je_s_quote:     db '"'
je_s_lbrack:    db '['
je_s_rbrack:    db ']'
je_s_lbrace:    db '{'
je_s_rbrace:    db '}'
je_s_empty_list: db "[]"
je_s_empty_dict: db "{}"
je_s_null:      db "null"
je_s_true:      db "true"
je_s_false:     db "false"
je_s_qnull:     db '"null"'
je_s_qtrue:     db '"true"'
je_s_qfalse:    db '"false"'
je_s_nan:       db "NaN"
je_s_inf:       db "Infinity"
je_s_neginf:    db "-Infinity"
je_err_bad_key_tpl: db "keys must be str, int, float, bool or None, not ", 1, 0

align 8
je_call_kwnames:
    dq je_kw_obj, je_kw_indent, 0
