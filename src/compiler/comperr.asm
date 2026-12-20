; comperr.asm - how a compile REPORTS, rather than what it compiles
;
; The compiler cannot raise.  raise_exception tail-jumps into
; eval_exception_unwind, which calls fatal_error when there is no live
; interpreter frame -- and `./apython foo.py` compiles before any frame
; exists.  So an error is RECORDED (comp_error and its two siblings write
; Comp.err, first one wins), every buffer is freed, and only then is the
; SyntaxError built and made pending.  Warnings defer the same way, for the
; same reason.
;
; What lives here: the recording side (comp_error, comp_error_span,
; comp_error_node), the message builder for messages that name something
; (comp_msg_*), the location a SyntaxError carries (comp_attach_location and
; the source line it quotes), and the warning queue.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"
%include "compiler.inc"

extern dict_get
extern obj_call_n
extern str_from_cstr_heap
extern ap_memcpy
extern exc_SyntaxError_type
extern exc_IndentationError_type
extern exc_TabError_type
extern tuple_new
extern dict_new
extern dict_set
extern str_from_cstr
extern obj_decref
extern str_new_heap
extern ast_at
extern ast_span_at
extern rbt_append_cstr
extern msg_append_i64
extern type_is_subtype
extern import_module
extern comp_set_pending
extern stat

section .text

AL_NATTRS equ 6

section .rodata
align 8
al_attrs:                       ; of the location tuple's fields, in order
    dq al_a_filename, al_a_lineno, al_a_offset, al_a_text, al_a_end_lineno
    dq al_a_end_offset
al_a_filename:   db "filename", 0
al_a_lineno:     db "lineno", 0
al_a_offset:     db "offset", 0
al_a_text:       db "text", 0
al_a_end_lineno: db "end_lineno", 0
al_a_end_offset: db "end_offset", 0

section .text

;; ============================================================================
;; comp_attach_location(rdi = Comp *c, rsi = PyExceptionObject *exc) -> nothing
;; Replace the exception's args with (msg, (filename, lineno, offset, text)).
;; Best-effort: on any allocation failure the bare message is left alone.
;; ============================================================================
AL_INNER equ 24
AL_OUTER equ 32
AL_FRAME equ 56           ; + 3 pushes = 80
DEF_FUNC comp_attach_location, AL_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi

    ; Only the syntax errors carry a position.
    mov rax, [rbx + Comp.err + CompErr.type]
    IS_TYPE rax, exc_SyntaxError_type
    je .go
    IS_TYPE rax, exc_IndentationError_type
    je .go
    IS_TYPE rax, exc_TabError_type
    jne .done
.go:
    mov edi, 6
    call tuple_new
    test rax, rax
    jz .done
    mov [rbp - AL_INNER], rax

    mov rdx, [rax + PyTupleObject.ob_item]
    mov rcx, [rbx + Comp.filename]
    test rcx, rcx
    jnz .have_file
    LOAD_NONE rcx
.have_file:
    INCREF rcx
    mov [rdx], rcx

    mov rsi, [rbp - AL_INNER]
    mov rsi, [rsi + PyTupleObject.ob_item]
    mov ecx, [rbx + Comp.err + CompErr.lineno]
    V_PACK_I64 rcx, rdx
    mov [rsi + 8], rcx

    cmp dword [rbx + Comp.err + CompErr.exact], 0
    je .convert
    mov rax, [rbx + Comp.err + CompErr.text]
    mov qword [rbx + Comp.err + CompErr.text], 0
    mov [rsi + 24], rax
    movsxd rcx, dword [rbx + Comp.err + CompErr.col]
    V_PACK_I64 rcx, rdx
    mov [rsi + 16], rcx
    movsxd rcx, dword [rbx + Comp.err + CompErr.end_lineno]
    V_PACK_I64 rcx, rdx
    mov [rsi + 32], rcx
    movsxd rcx, dword [rbx + Comp.err + CompErr.end_col]
    V_PACK_I64 rcx, rdx
    mov [rsi + 40], rcx
    jmp .located
.convert:
    ; Fetch the line text first so byte columns can be converted to 1-based
    ; Unicode character offsets for UTF-8 lines.  Post-parse (symtab/codegen)
    ; errors only attach source text when filename is an existing file on disk,
    ; matching CPython's _PyErr_ProgramDecodedTextObject.
    cmp dword [rbx + Comp.err + CompErr.bare], 0
    jne .from_file
    cmp dword [rbx + Comp.post_parse], COMP_PARSE
    je .fetch_line
.from_file:
    mov rdi, [rbx + Comp.filename]
    call comp_filename_is_file
    test eax, eax
    jnz .fetch_line
    xor r13d, r13d
    xor eax, eax
    jmp .have_line_res
.fetch_line:
    mov rdi, rbx
    mov esi, [rbx + Comp.err + CompErr.lineno]
    call comp_line_text
    mov r13, rax                        ; PyStrObject* or 0
.have_line_res:
    test rax, rax
    jnz .have_text
    ; A slot in a tuple must hold a real Value: None, not NULL.
    LOAD_NONE rax
    INCREF rax
.have_text:
    mov rdx, [rbp - AL_INNER]
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov [rdx + 24], rax

    ; CPython's parser offsets are 1-based in code points; post-parse compiler
    ; errors report 1-based UTF-8 byte offsets directly from the AST span.
    ; Sentinel -2 emits offset 0 (no caret), matching CPython's lone `\` EOF.
    movsxd rcx, dword [rbx + Comp.err + CompErr.col]
    cmp rcx, -2
    jne .col_normal
    xor eax, eax
    jmp .col_pack
.col_normal:
    test rcx, rcx
    jns .col_ok
    xor ecx, ecx
.col_ok:
    cmp dword [rbx + Comp.post_parse], 0
    je .col_to_char
    mov rax, rcx
    jmp .col_inc
.col_to_char:
    mov rdi, r13
    mov rsi, rcx
    call comp_byte_to_char_col
.col_inc:
    inc rax
.col_pack:
    V_PACK_I64 rax, rdx
    mov rsi, [rbp - AL_INNER]
    mov rsi, [rsi + PyTupleObject.ob_item]
    mov [rsi + 16], rax

    ; CPython's tuple has six fields; the last two are the end of the span,
    ; and its offset is one-based like the first one.
    mov rdx, [rbp - AL_INNER]
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov ecx, [rbx + Comp.err + CompErr.end_lineno]
    V_PACK_I64 rcx, rsi
    mov [rdx + 32], rcx
    ; end_col is NOT clamped the way col is (negative sentinels encode 0 / -1).
    movsxd rax, dword [rbx + Comp.err + CompErr.end_col]
    test rax, rax
    js .end_col_ready
    cmp dword [rbx + Comp.post_parse], 0
    jne .end_col_ready
    mov ecx, [rbx + Comp.err + CompErr.end_lineno]
    cmp ecx, [rbx + Comp.err + CompErr.lineno]
    je .end_col_count
    ; On a later line: CPython still measures it on the first, and the column
    ; goes no further than that one does.
    test r13, r13
    jz .end_col_ready
    cmp rax, [r13 + PyStrObject.ob_size]
    cmova rax, [r13 + PyStrObject.ob_size]
.end_col_count:
    ; One byte on and one character back, which differ from the plain count
    ; where the line shows a U+FFFD for a byte that does not decode.
    mov rdi, r13
    lea rsi, [rax + 1]
    call comp_byte_to_char_col
    dec rax
.end_col_ready:
    inc rax
    V_PACK_I64 rax, rsi
    mov rdx, [rbp - AL_INNER]
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov [rdx + 40], rax
.located:
    cmp dword [rbx + Comp.err + CompErr.bare], 0
    jne .bare

    mov edi, 2
    call tuple_new
    test rax, rax
    jz .free_inner
    mov [rbp - AL_OUTER], rax
    mov rdx, [rax + PyTupleObject.ob_item]

    ; args[0] is the message the exception already carries.
    mov rcx, [r12 + PyExceptionObject.exc_args]
    test rcx, rcx
    jz .no_msg
    cmp qword [rcx + PyTupleObject.ob_size], 0
    jle .no_msg
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov rcx, [rcx]
    INCREF_V rcx, r8
    mov [rdx], rcx
    jmp .have_msg
.no_msg:
    mov qword [rdx], 0
.have_msg:
    mov rcx, [rbp - AL_INNER]
    mov [rdx + 8], rcx

    mov rdi, [r12 + PyExceptionObject.exc_args]
    mov rax, [rbp - AL_OUTER]
    mov [r12 + PyExceptionObject.exc_args], rax
    test rdi, rdi
    jz .done
    call obj_decref
    jmp .done

.bare:
    ; The tuple's six fields as attributes of their own.
    cmp qword [r12 + PyExceptionObject.exc_dict], 0
    jne .have_dict
    call dict_new
    mov [r12 + PyExceptionObject.exc_dict], rax
.have_dict:
    xor r13d, r13d
.next_attr:
    lea rax, [rel al_attrs]
    mov rdi, [rax + r13*8]
    call str_from_cstr
    mov [rbp - AL_OUTER], rax
    mov rdi, [r12 + PyExceptionObject.exc_dict]
    mov rsi, rax
    mov rdx, [rbp - AL_INNER]
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov rdx, [rdx + r13*8]
    call dict_set               ; err: a str key compares and hashes itself
    mov rdi, [rbp - AL_OUTER]
    call obj_decref
    inc r13d
    cmp r13d, AL_NATTRS
    jb .next_attr
.free_inner:
    mov rdi, [rbp - AL_INNER]
    call obj_decref
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC comp_attach_location

;; ============================================================================
;; comp_filename_is_file(rdi = PyStrObject *filename or 0) -> eax = 1 or 0
;; Returns 1 if filename names an existing regular file on disk, else 0.
;; ============================================================================
CF_STAT  equ 144                ; struct stat (144 bytes)
CF_FRAME equ 144                ; + 0 pushes = 144, 16-aligned
DEF_FUNC comp_filename_is_file, CF_FRAME
    test rdi, rdi
    jz .no
    mov rcx, [rdi + PyStrObject.ob_size]
    test rcx, rcx
    jle .no
    lea r8, [rdi + PyStrObject.data]
    xor edx, edx
.nul_scan:
    cmp rdx, rcx
    jae .do_stat
    cmp byte [r8 + rdx], 0
    je .no
    inc rdx
    jmp .nul_scan
.do_stat:
    mov rdi, r8
    lea rsi, [rbp - CF_STAT]
    call stat
    test eax, eax
    jnz .no
    mov eax, [rbp - CF_STAT + 24]       ; Linux x86-64 struct stat.st_mode
    and eax, 0xF000
    cmp eax, 0x8000                     ; S_IFREG
    jne .no
    mov eax, 1
    leave
    ret
.no:
    xor eax, eax
    leave
    ret
END_FUNC comp_filename_is_file

;; ============================================================================
;; comp_byte_to_char_col(rdi = PyStrObject *line_str or 0, rsi = byte_col >= 0)
;;   -> rax = 0-based Unicode code-point column
;; Counts UTF-8 non-continuation bytes in line_str[0 .. min(byte_col, ob_size)).
;; ============================================================================
DEF_FUNC_BARE_LOCAL comp_byte_to_char_col
    test rdi, rdi
    jz .cbtc_raw
    mov rcx, [rdi + PyStrObject.ob_size]
    mov rdx, rsi
    cmp rdx, rcx
    jbe .cbtc_bound
    mov rdx, rcx
.cbtc_bound:
    lea r8, [rdi + PyStrObject.data]
    xor eax, eax
    xor ecx, ecx
.cbtc_loop:
    cmp rcx, rdx
    jae .cbtc_tail
    movzx r9d, byte [r8 + rcx]
    and r9d, 0xC0
    cmp r9d, 0x80
    je .cbtc_next
    inc rax
.cbtc_next:
    inc rcx
    jmp .cbtc_loop
.cbtc_tail:
    ; Preserve any offset past end-of-line (e.g. byte_col == ob_size + 1).
    sub rsi, rdx
    add rax, rsi
    ret
.cbtc_raw:
    mov rax, rsi
    ret
END_FUNC comp_byte_to_char_col

;; ============================================================================
;; comp_line_text(Comp *c, int lineno) -> PyStrObject*, or 0
;; The source of one line, newline included, as CPython's SyntaxError.text is.
;; ============================================================================
LT_LINE  equ 16
LT_LEN   equ 24
LT_START equ 32
LT_FRAME equ 40           ; + 1 push = 48
DEF_FUNC_LOCAL comp_line_text, LT_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - LT_LINE], rsi
    cmp rsi, 1
    jl .none
    mov rax, [rbx + Comp.src]
    test rax, rax
    jz .none

    ; Walk to the start of the wanted line.
    xor ecx, ecx                        ; byte position
    mov edx, 1                          ; current line number
.scan:
    cmp rdx, [rbp - LT_LINE]
    jae .found
    cmp rcx, [rbx + Comp.srclen]
    jae .none
    cmp byte [rax + rcx], 10
    jne .scan_next
    inc rdx
.scan_next:
    inc rcx
    jmp .scan
.found:
    mov [rbp - LT_START], rcx
    ; And to its end, keeping the newline the way CPython does.
.end_scan:
    cmp rcx, [rbx + Comp.srclen]
    jae .have_end
    inc rcx
    cmp byte [rax + rcx - 1], 10
    jne .end_scan
.have_end:
    mov rdx, rcx
    sub rdx, [rbp - LT_START]
    jz .none
    add rax, [rbp - LT_START]
    mov [rbp - LT_START], rax           ; from here on, where it begins
    mov [rbp - LT_LEN], rdx

    ; A line of a file is shown as it is there.  One of a string is what the
    ; tokenizer holds: with the newline exec mode ends the source in, but
    ; without any when a token has gone on past it.
    cmp dword [rbx + Comp.post_parse], COMP_PARSE
    jne .lt_make
    extern syn_source_is_file
    cmp byte [rel syn_source_is_file], 0
    jne .lt_make
    cmp dword [rbx + Comp.mode], CMODE_EXEC
    jne .lt_string
    mov rdi, [rbx + Comp.filename]
    call comp_filename_is_file
    test eax, eax
    jnz .lt_make
.lt_string:
    mov rax, [rbp - LT_START]
    mov rdx, [rbp - LT_LEN]
    mov ecx, [rbx + Comp.err + CompErr.end_lineno]
    cmp ecx, [rbx + Comp.err + CompErr.lineno]
    jle .lt_last
    cmp byte [rax + rdx - 1], 10
    jne .lt_make
    dec qword [rbp - LT_LEN]
    jz .none
    jmp .lt_make
.lt_last:
    cmp byte [rax + rdx - 1], 10
    je .lt_make
    cmp dword [rbx + Comp.mode], CMODE_EXEC
    jne .lt_make
    lea rdi, [rdx + 1]
    extern ap_malloc, ap_free
    call ap_malloc
    mov rsi, [rbp - LT_START]
    mov [rbp - LT_START], rax
    mov rdi, rax
    mov rcx, [rbp - LT_LEN]
    rep movsb
    mov byte [rdi], 10
    inc qword [rbp - LT_LEN]
    mov rdi, [rbp - LT_START]
    mov rsi, [rbp - LT_LEN]
    call ce_str_utf8_replace
    mov rbx, rax
    mov rdi, [rbp - LT_START]
    call ap_free
    mov rax, rbx
    pop rbx
    leave
    ret
.lt_make:
    mov rdi, [rbp - LT_START]
    mov rsi, [rbp - LT_LEN]
    call ce_str_utf8_replace
    pop rbx
    leave
    ret
.none:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC comp_line_text

;; ============================================================================
;; ce_str_utf8_replace(rdi = const uint8_t *p, rsi = len) -> PyStrObject* or 0
;; Decodes raw bytes as UTF-8, replacing malformed maximal subparts with U+FFFD.
;; ============================================================================
CSUR_P     equ 8
CSUR_LEN   equ 16
CSUR_BUF   equ 24
CSUR_OUT   equ 32
CSUR_FRAME equ 40           ; + 1 push (rbx) = 48, 16-aligned
DEF_FUNC ce_str_utf8_replace, CSUR_FRAME
    push rbx
    mov [rbp - CSUR_P], rdi
    mov [rbp - CSUR_LEN], rsi
    extern bytes_utf8_check
    call bytes_utf8_check
    cmp rax, -1
    jne .csur_slow
    mov rdi, [rbp - CSUR_P]
    mov rsi, [rbp - CSUR_LEN]
    call str_new_heap
    pop rbx
    leave
    ret
.csur_slow:
    mov rdi, [rbp - CSUR_LEN]
    lea rdi, [rdi + rdi*2 + 8]          ; worst case 3 bytes per byte
    call ap_malloc
    test rax, rax
    jz .csur_ret0
    mov [rbp - CSUR_BUF], rax
    mov qword [rbp - CSUR_OUT], 0
    xor ebx, ebx                        ; read offset
.csur_loop:
    mov rcx, [rbp - CSUR_LEN]
    sub rcx, rbx
    jbe .csur_finish
    mov rdi, [rbp - CSUR_P]
    add rdi, rbx
    mov rsi, rcx
    call bytes_utf8_check               ; rax = bad pos or -1, r8 = bad span
    cmp rax, -1
    je .csur_copy_tail
    push rax
    push r8
    test rax, rax
    jz .csur_emit_fffd
    mov rdi, [rbp - CSUR_BUF]
    add rdi, [rbp - CSUR_OUT]
    mov rsi, [rbp - CSUR_P]
    add rsi, rbx
    mov rdx, rax
    call ap_memcpy
    mov rax, [rsp + 8]
    add [rbp - CSUR_OUT], rax
.csur_emit_fffd:
    mov rdi, [rbp - CSUR_BUF]
    mov rcx, [rbp - CSUR_OUT]
    mov byte [rdi + rcx], 0xEF
    mov byte [rdi + rcx + 1], 0xBF
    mov byte [rdi + rcx + 2], 0xBD
    add rcx, 3
    mov [rbp - CSUR_OUT], rcx
    pop r8
    pop rax
    add rbx, rax
    add rbx, r8
    jmp .csur_loop
.csur_copy_tail:
    mov rcx, [rbp - CSUR_LEN]
    sub rcx, rbx
    mov rdi, [rbp - CSUR_BUF]
    add rdi, [rbp - CSUR_OUT]
    mov rsi, [rbp - CSUR_P]
    add rsi, rbx
    mov rdx, rcx
    push rcx
    sub rsp, 8
    call ap_memcpy
    add rsp, 8
    pop rcx
    add [rbp - CSUR_OUT], rcx
.csur_finish:
    mov rdi, [rbp - CSUR_BUF]
    mov rsi, [rbp - CSUR_OUT]
    call str_new_heap
    push rax
    sub rsp, 8
    mov rdi, [rbp - CSUR_BUF]
    call ap_free
    add rsp, 8
    pop rax
    pop rbx
    leave
    ret
.csur_ret0:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ce_str_utf8_replace

;; ============================================================================
;; (was compiler/comperr.asm)
;; ============================================================================

section .text

section .text

;; ============================================================================
;; comp_msg_start() -> rax = the message buffer, empty
;; comp_msg_cstr(rdi = a position in it, rsi = text) -> rax = the new position
;; comp_msg_name(rdi = a position in it, rsi = a str) -> rax = likewise
;; comp_msg_i64(rdi = a position in it, rsi = a number) -> rax = likewise
;;
;; Some of CPython's syntax errors name something the source decides: the line
;; a string literal was detected on, the digit that is wrong for a base, the
;; statement an indented block was expected after.  CompErr.msg is a borrowed
;; `const char *`, so those need storage that outlives the compile -- and one
;; static buffer is enough, because the FIRST error wins and is consumed once,
;; by comp_set_pending, before the compiler is entered again.
;; ============================================================================
;; ============================================================================
;; comp_msg_start() -> rax = the message buffer, emptied
;; ============================================================================
DEF_FUNC_BARE comp_msg_start
    TS_LEA rax, ts_errbuf
    mov byte [rax], 0
    mov qword [gs:ThreadState.ts_errname], 0
    ret
END_FUNC comp_msg_start

;; ============================================================================
;; comp_msg_cstr(rdi = a position in the buffer, rsi = text) -> rax = the NUL
;; it wrote, which is where the next piece goes
;; ============================================================================
DEF_FUNC comp_msg_cstr
    call rbt_append_cstr
    leave
    ret
END_FUNC comp_msg_cstr

;; ============================================================================
;; comp_msg_name(rdi = a position in the buffer, rsi = PyStrObject *name)
;;   -> rax = the NUL it wrote
;;
;; A name of the program's own, which may be of any length and the buffer is
;; not: a long one is left out, one byte that no UTF-8 text has marks its
;; place, and comp_msg_exc puts it there.  The compilation owns the str, and a
;; message has room for one.
;; ============================================================================
CMN_INLINE equ 80           ; what rbt_append_cstr takes whole
global comp_msg_name
DEF_FUNC comp_msg_name
    cmp qword [rsi + PyStrObject.ob_size], CMN_INLINE
    ja .long
    add rsi, PyStrObject.data
    call rbt_append_cstr
    leave
    ret
.long:
    mov [gs:ThreadState.ts_errname], rsi
    mov word [rdi], 0x00ff
    lea rax, [rdi + 1]
    leave
    ret
END_FUNC comp_msg_name

;; ============================================================================
;; comp_msg_exc(rdi = PyTypeObject *type, rsi = const char *msg)
;;   -> rax = a new exception whose message is msg with its long name put in
;; ============================================================================
CME_TYPE  equ 8
CME_MSG   equ 16
CME_LEN   equ 24
CME_BUF   equ 32
CME_AT    equ 40
CME_FRAME equ 48
extern exc_from_cstr
global comp_msg_exc
DEF_FUNC comp_msg_exc, CME_FRAME
    mov [rbp - CME_TYPE], rdi
    mov [rbp - CME_MSG], rsi
    xor ecx, ecx
    mov rdx, -1
.scan:
    mov al, [rsi + rcx]
    test al, al
    jz .scanned
    cmp al, 0xff
    cmove rdx, rcx
    inc rcx
    jmp .scan
.scanned:
    cmp rdx, -1
    je .plain
    mov [rbp - CME_AT], rdx
    mov [rbp - CME_LEN], rcx
    mov rdi, [gs:ThreadState.ts_errname]
    test rdi, rdi
    jz .plain                           ; a byte of the source, not the mark
    add rcx, [rdi + PyStrObject.ob_size]
    mov rdi, rcx
    call ap_malloc
    mov [rbp - CME_BUF], rax
    mov rdi, rax
    mov rsi, [rbp - CME_MSG]
    mov rcx, [rbp - CME_AT]
    rep movsb
    mov rax, [gs:ThreadState.ts_errname]
    lea rsi, [rax + PyStrObject.data]
    mov rcx, [rax + PyStrObject.ob_size]
    rep movsb
    mov rsi, [rbp - CME_MSG]
    mov rcx, [rbp - CME_AT]
    lea rsi, [rsi + rcx + 1]            ; past the mark
    neg rcx
    add rcx, [rbp - CME_LEN]            ; and with the NUL
    rep movsb
    mov rdi, [rbp - CME_TYPE]
    mov rsi, [rbp - CME_BUF]
    call exc_from_cstr
    mov rdi, [rbp - CME_BUF]
    mov [rbp - CME_BUF], rax
    call ap_free
    mov rax, [rbp - CME_BUF]
    leave
    ret
.plain:
    mov rdi, [rbp - CME_TYPE]
    mov rsi, [rbp - CME_MSG]
    call exc_from_cstr
    leave
    ret
END_FUNC comp_msg_exc

;; ============================================================================
;; comp_msg_i64(rdi = a position in the buffer, rsi = a number) -> rax = the
;; NUL it wrote
;; ============================================================================
DEF_FUNC comp_msg_i64
    call msg_append_i64
    leave
    ret
END_FUNC comp_msg_i64

;; ============================================================================
;; comp_msg_utf8(rdi = a position in the buffer, rsi = a code point)
;;   -> rax = the NUL it wrote
;;
;; The character itself, for the messages that show it: CPython says
;; `invalid character '#' (U+0023)` and the quotes want the real thing
;; between them.  A surrogate or an out-of-range value writes nothing, which
;; leaves the code point in the parentheses as the only report -- and is what
;; the non-printable wording does on purpose anyway.
;; ============================================================================
global comp_msg_utf8
DEF_FUNC_BARE comp_msg_utf8
    mov rax, rdi
    cmp esi, 0x110000
    jae .cmu_done
    mov ecx, esi
    and ecx, ~0x7ff
    cmp ecx, 0xd800
    je .cmu_done                    ; a lone surrogate is not encodable
    cmp esi, 0x80
    jb .cmu_one
    cmp esi, 0x800
    jb .cmu_two
    cmp esi, 0x10000
    jb .cmu_three
    mov ecx, esi
    shr ecx, 18
    or cl, 0xf0
    mov [rax], cl
    mov ecx, esi
    shr ecx, 12
    and cl, 0x3f
    or cl, 0x80
    mov [rax + 1], cl
    mov ecx, esi
    shr ecx, 6
    and cl, 0x3f
    or cl, 0x80
    mov [rax + 2], cl
    mov ecx, esi
    and cl, 0x3f
    or cl, 0x80
    mov [rax + 3], cl
    add rax, 4
    jmp .cmu_done
.cmu_three:
    mov ecx, esi
    shr ecx, 12
    or cl, 0xe0
    mov [rax], cl
    mov ecx, esi
    shr ecx, 6
    and cl, 0x3f
    or cl, 0x80
    mov [rax + 1], cl
    mov ecx, esi
    and cl, 0x3f
    or cl, 0x80
    mov [rax + 2], cl
    add rax, 3
    jmp .cmu_done
.cmu_two:
    mov ecx, esi
    shr ecx, 6
    or cl, 0xc0
    mov [rax], cl
    mov ecx, esi
    and cl, 0x3f
    or cl, 0x80
    mov [rax + 1], cl
    add rax, 2
    jmp .cmu_done
.cmu_one:
    mov [rax], sil
    inc rax
.cmu_done:
    mov byte [rax], 0
    ret
END_FUNC comp_msg_utf8

;; ============================================================================
;; comp_msg_ucode(rdi = a position in the buffer, rsi = a code point)
;;   -> rax = the NUL it wrote
;;
;; `U+00A0`: CPython's spelling, uppercase hex, at least four digits and more
;; when the code point needs them.
;; ============================================================================
global comp_msg_ucode
DEF_FUNC_BARE comp_msg_ucode
    mov byte [rdi], 'U'
    mov byte [rdi + 1], '+'
    add rdi, 2
    mov ecx, 20                     ; the top nibble of 0x10FFFF's six
.cmc_skip:
    cmp ecx, 12
    jle .cmc_emit
    mov eax, esi
    shr eax, cl
    and eax, 0x0f
    jnz .cmc_emit
    sub ecx, 4
    jmp .cmc_skip
.cmc_emit:
    mov eax, esi
    shr eax, cl
    and eax, 0x0f
    cmp eax, 10
    jb .cmc_digit
    add eax, 'A' - 10
    jmp .cmc_store
.cmc_digit:
    add eax, '0'
.cmc_store:
    mov [rdi], al
    inc rdi
    sub ecx, 4
    jns .cmc_emit
    mov byte [rdi], 0
    mov rax, rdi
    ret
END_FUNC comp_msg_ucode

;; ============================================================================
;; comp_msg_hex2(rdi = a position in the buffer, rsi = a byte)
;;   -> rax = the NUL it wrote
;;
;; Two lowercase hex digits, for a message that names a raw byte rather than a
;; character: `invalid non-UTF-8 byte 0xe9`.  comp_msg_ucode is the other
;; spelling, uppercase and at least four digits, for a code point.
;; ============================================================================
DEF_FUNC_BARE_LOCAL comp_msg_hex2
    mov ecx, 4
.cmh_emit:
    mov eax, esi
    shr eax, cl
    and eax, 0x0f
    cmp eax, 10
    jb .cmh_digit
    add eax, 'a' - 10
    jmp .cmh_store
.cmh_digit:
    add eax, '0'
.cmh_store:
    mov [rdi], al
    inc rdi
    sub ecx, 4
    jns .cmh_emit
    mov byte [rdi], 0
    mov rax, rdi
    ret
END_FUNC comp_msg_hex2


section .bss
cew_warn_explicit: resq 1   ; warnings.warn_explicit, imported once
cpw_n:     resd 1           ; warnings recorded before the interpreter existed
alignb 8
cpw_file:  resq 1           ; the filename they belong to, owned
cpw_warns: resb CompWarn_size * COMP_MAX_WARNS
section .text

;; ============================================================================
;; comp_warn(Comp *c, const char *msg, int lineno) -> nothing
;;
;; Record a SyntaxWarning for comp_emit_warnings to raise once the compile is
;; over.  Nothing here may call into Python: `./apython foo.py` compiles
;; before any frame exists, which is why the error protocol defers too.  Past
;; COMP_MAX_WARNS the rest are dropped -- CPython emits one per occurrence,
;; and a file with sixteen of these has been told.
;; ============================================================================
global comp_warn
DEF_FUNC_BARE comp_warn
    xor ecx, ecx
    mov r8d, edx
    mov r9d, -1
    jmp comp_warn_span
END_FUNC comp_warn

;; ============================================================================
;; comp_warn_span(rdi = Comp*, rsi = msg, edx = lineno, ecx = col,
;;                r8d = end_lineno, r9d = end_col) -> nothing
;; ============================================================================
global comp_warn_span
DEF_FUNC_BARE comp_warn_span
    mov eax, [rdi + Comp.warn_n]
    cmp eax, COMP_MAX_WARNS
    jae .cw_full
    push r10
    lea r10, [rdi + Comp.warns]
    imul eax, eax, CompWarn_size
    add r10, rax
    mov [r10 + CompWarn.lineno], edx
    mov [r10 + CompWarn.col], ecx
    mov [r10 + CompWarn.end_lineno], r8d
    mov [r10 + CompWarn.end_col], r9d
    inc dword [rdi + Comp.warn_n]
    xor edx, edx
.cw_copy:
    cmp edx, COMP_WARN_TEXT - 1
    jae .cw_end
    movzx eax, byte [rsi + rdx]
    mov [r10 + CompWarn.msg + rdx], al
    test al, al
    jz .cw_pop
    inc edx
    jmp .cw_copy
.cw_end:
    mov byte [r10 + CompWarn.msg + rdx], 0
.cw_pop:
    pop r10
.cw_full:
    ret
END_FUNC comp_warn_span

;; ============================================================================
;; comp_emit_warnings(Comp *c) -> rax = 1, or 0 with an exception pending
;;
;; warnings.warn_explicit(msg, SyntaxWarning, filename, lineno), once per
;; recorded warning.  That entry point takes the position rather than reading
;; it off a frame, which is exactly why CPython's compiler uses it too -- and
;; it is why this can run at all here.  A filter set to "error" turns the
;; warning into a raise, and then the compile fails with it.
;;
;; The module is imported lazily and cached, as builtin_open_fn does for _io:
;; importing warnings from comp_init would run Python before main() is ready.
;; ============================================================================
CEW_C     equ 8
CEW_FN    equ 16
CEW_ARGS  equ 64            ; four Values, ending here
CEW_TMP   equ 72            ; a temporary held across a call
CEW_FRAME equ 72            ; + 1 push = 80, 16-aligned
global comp_emit_warnings
DEF_FUNC comp_emit_warnings, CEW_FRAME
    push rbx
    mov [rbp - CEW_C], rdi
    mov ebx, [rdi + Comp.warn_n]
    test ebx, ebx
    jz .cew_none

    ; Nothing can be imported before import_init has run, and
    ; `./apython foo.py` compiles first: sys.modules is the flag for it.
    ; A warning recorded that early is held in a process-global queue and
    ; flushed by main once the interpreter is up.
    extern sys_modules_dict
    cmp qword [rel sys_modules_dict], 0
    je .cew_defer

    call cew_lookup_warn_explicit
    test rax, rax
    jz .cew_failed
.cew_have_fn:
    mov [rbp - CEW_FN], rax

    xor ebx, ebx
.cew_loop:
    mov rdi, [rbp - CEW_C]
    cmp ebx, [rdi + Comp.warn_n]
    jae .cew_none

    lea rcx, [rdi + Comp.warns]
    imul eax, ebx, CompWarn_size
    add rcx, rax
    mov [rbp - CEW_TMP], rcx
    lea rdi, [rcx + CompWarn.msg]
    call str_from_cstr_heap
    mov rcx, [rbp - CEW_TMP]
    test rax, rax
    jz .cew_failed
    mov [rbp - CEW_ARGS], rax
    extern exc_SyntaxWarning_type
    lea rax, [rel exc_SyntaxWarning_type]
    mov [rbp - CEW_ARGS + 8], rax
    mov rdi, [rbp - CEW_C]
    mov rax, [rdi + Comp.filename]
    mov [rbp - CEW_ARGS + 16], rax
    mov eax, [rcx + CompWarn.lineno]
    V_PACK_I64 rax, rdx
    mov [rbp - CEW_ARGS + 24], rax

    mov rdi, [rbp - CEW_FN]
    lea rsi, [rbp - CEW_ARGS]
    mov edx, 4
    call obj_call_n             ; err: .cew_raised, below
    mov [rbp - CEW_TMP], rax
    mov rdi, [rbp - CEW_ARGS]
    call obj_decref
    mov rax, [rbp - CEW_TMP]
    test rax, rax
    jz .cew_raised
    XDECREF_V rax, rcx
    inc ebx
    jmp .cew_loop

.cew_none:
    mov rdi, [rbp - CEW_C]
    mov dword [rdi + Comp.warn_n], 0
    mov eax, 1
    pop rbx
    leave
    ret

.cew_defer:
    ; Move what is recorded to the process-global queue, keeping the
    ; filename alive: the Comp is about to be freed.
    mov rdi, [rbp - CEW_C]
    call comp_defer_warnings
    jmp .cew_none

.cew_failed:
    ; The warning could not be emitted, which is not the program's fault:
    ; drop it and let the compile succeed.  Anything the import left pending
    ; goes with it.
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .cew_none
    mov qword [gs:ThreadState.current_exception], 0
    mov rdi, rax
    call obj_decref
    jmp .cew_none

.cew_raised:
    ; A filter set to "error" turned it into a raise.  CPython replaces the
    ; SyntaxWarning with a SyntaxError carrying the same text, so what the
    ; programmer sees is a compile error with a caret, not a warning class
    ; escaping from compile().
    mov rdi, [rbp - CEW_C]
    mov dword [rdi + Comp.warn_n], 0
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .cew_raised_done
    mov rdi, rax
    mov rsi, [rax + PyObject.ob_type]
    lea rax, [rel exc_SyntaxWarning_type]
    mov rdi, rsi
    mov rsi, rax
    call type_is_subtype
    test eax, eax
    jz .cew_raised_done
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    ; The record ebx stopped at is the one that raised.
    mov rdi, [rbp - CEW_C]
    mov dword [rdi + Comp.post_parse], 0
    lea rax, [rdi + Comp.warns]
    imul edx, ebx, CompWarn_size
    add rax, rdx
    lea rdx, [rax + CompWarn.msg]
    mov ecx, [rax + CompWarn.lineno]
    mov r8d, [rax + CompWarn.col]
    mov r9d, [rax + CompWarn.end_lineno]
    mov r10d, [rax + CompWarn.end_col]
    lea rsi, [rel exc_SyntaxError_type]
    call comp_error_span
    mov rdi, [rbp - CEW_C]
    call comp_set_pending
.cew_raised_done:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC comp_emit_warnings

;; ============================================================================
;; comp_defer_warnings(Comp *c) -> nothing
;;
;; The process-global half of the channel.  `./apython foo.py` compiles
;; before import_init has run, so there is no `warnings` to call and no
;; sys.modules to find it in; what the tokenizer recorded is moved here and
;; main flushes it once the interpreter is up.  The filename is kept alive
;; because the Comp that owned it is freed on the way out.
;; ============================================================================
DEF_FUNC_BARE_LOCAL comp_defer_warnings
    push rbx
    mov rbx, rdi
    mov ecx, [rbx + Comp.warn_n]
    test ecx, ecx
    jz .cdw_done
    cmp qword [rel cpw_file], 0
    jne .cdw_done               ; one file's worth is all this ever needs
    mov rax, [rbx + Comp.filename]
    test rax, rax
    jz .cdw_done
    mov [rel cpw_file], rax
    INCREF rax
    xor edx, edx
.cdw_copy:
    cmp edx, ecx
    jae .cdw_stored
    imul r8d, edx, CompWarn_size
    lea rsi, [rbx + Comp.warns]
    add rsi, r8
    lea rdi, [rel cpw_warns]
    add rdi, r8
    push rdx
    push rcx
    mov edx, CompWarn_size
    call ap_memcpy
    pop rcx
    pop rdx
    inc edx
    jmp .cdw_copy
.cdw_stored:
    mov [rel cpw_n], ecx
.cdw_done:
    pop rbx
    ret
END_FUNC comp_defer_warnings

;; ============================================================================
;; comp_flush_warnings() -> nothing
;;
;; Emit what comp_defer_warnings put aside, and forget it either way.  Called
;; from main once import_init has run, and harmless before that: the queue is
;; empty unless a compile already happened, and sys.modules says whether
;; anything can be imported yet.
;; ============================================================================
CFW_ARGS  equ 32            ; four Values, ending here
CFW_FN    equ 40
CFW_TMP   equ 48            ; a temporary held across a call
CFW_FRAME equ 56            ; + 1 push = 64, 16-aligned
global comp_flush_warnings
DEF_FUNC comp_flush_warnings, CFW_FRAME
    push rbx
    cmp dword [rel cpw_n], 0
    je .cfw_done
    cmp qword [rel sys_modules_dict], 0
    je .cfw_done

    mov rdi, [rel cpw_file]
    call cew_lookup_warn_explicit
    test rax, rax
    jz .cfw_drop
    mov [rbp - CFW_FN], rax

    xor ebx, ebx
.cfw_loop:
    cmp ebx, [rel cpw_n]
    jae .cfw_drop
    lea rcx, [rel cpw_warns]
    imul eax, ebx, CompWarn_size
    add rcx, rax
    mov [rbp - CFW_TMP], rcx
    lea rdi, [rcx + CompWarn.msg]
    call str_from_cstr_heap
    mov rcx, [rbp - CFW_TMP]
    test rax, rax
    jz .cfw_drop
    mov [rbp - CFW_ARGS], rax
    lea rax, [rel exc_SyntaxWarning_type]
    mov [rbp - CFW_ARGS + 8], rax
    mov rax, [rel cpw_file]
    mov [rbp - CFW_ARGS + 16], rax
    mov eax, [rcx + CompWarn.lineno]
    V_PACK_I64 rax, rdx
    mov [rbp - CFW_ARGS + 24], rax

    mov rdi, [rbp - CFW_FN]
    lea rsi, [rbp - CFW_ARGS]
    mov edx, 4
    call obj_call_n             ; err: .cfw_drop, below
    mov [rbp - CFW_TMP], rax
    mov rdi, [rbp - CFW_ARGS]
    call obj_decref
    mov rax, [rbp - CFW_TMP]
    test rax, rax
    jz .cfw_drop                ; a filter set to "error" raised it
    XDECREF_V rax, rcx
    inc ebx
    jmp .cfw_loop

.cfw_drop:
    mov dword [rel cpw_n], 0
    mov rdi, [rel cpw_file]
    test rdi, rdi
    jz .cfw_done
    mov qword [rel cpw_file], 0
    call obj_decref
.cfw_done:
    pop rbx
    leave
    ret
END_FUNC comp_flush_warnings

;; ============================================================================
;; cew_lookup_warn_explicit() -> rax = warnings.warn_explicit, or 0
;; Imported once and cached for the process, the way builtin_open_fn caches
;; _io's opener: importing it any earlier runs a module body.
;; ============================================================================
CLW_TMP   equ 8
CLW_MOD   equ 16
CLW_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC cew_lookup_warn_explicit, CLW_FRAME
    mov rax, [rel cew_warn_explicit]
    test rax, rax
    jnz .clw_done

    CSTRING rdi, "warnings"
    call str_from_cstr_heap
    test rax, rax
    jz .clw_none
    mov [rbp - CLW_TMP], rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call import_module          ; err: its 0 is tested below, once the name is released
    mov [rbp - CLW_MOD], rax
    mov rdi, [rbp - CLW_TMP]
    call obj_decref
    cmp qword [rbp - CLW_MOD], 0
    je .clw_none

    CSTRING rdi, "warn_explicit"
    call str_from_cstr_heap
    test rax, rax
    jz .clw_none
    mov [rbp - CLW_TMP], rax
    mov rdi, [rbp - CLW_MOD]
    mov rdi, [rdi + PyModuleObject.mod_dict]
    mov rsi, rax
    call dict_get           ; err: a 0 goes to .clw_none, which clears what is pending
    mov [rbp - CLW_MOD], rax
    mov rdi, [rbp - CLW_TMP]
    call obj_decref
    mov rax, [rbp - CLW_MOD]
    test rax, rax
    jz .clw_none
    mov [rel cew_warn_explicit], rax    ; cache owns ref from dict_get
.clw_done:
    leave
    ret
.clw_none:
    ; Nothing could be imported.  Clear whatever the attempt left pending:
    ; a warning that cannot be emitted is not the program's error.
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .clw_zero
    mov qword [gs:ThreadState.current_exception], 0
    mov rdi, rax
    call obj_decref
.clw_zero:
    xor eax, eax
    leave
    ret
END_FUNC cew_lookup_warn_explicit

;; ============================================================================
;; comp_error(Comp *c, PyTypeObject *type, const char *msg, int lineno, int col)
;;   -> rax = 0, always, so callers can `jmp comp_error`-style tail into it and
;;      return the failure value in one go.
;;
;; The span defaults to the one character the error points at.  Where CPython's
;; is wider -- a whole token, or the subexpression a message is about -- the
;; caller says so with comp_error_span.
;; ============================================================================
DEF_FUNC_BARE comp_error
    push r9
    push r10
    sub rsp, 8                  ; entry 8 + two pushes + 8: 16-aligned call
    mov r9d, ecx
    lea r10d, [r8d + 1]
    call comp_error_span
    add rsp, 8
    pop r10
    pop r9
    ret
END_FUNC comp_error

;; ============================================================================
;; comp_error_span(Comp *c, PyTypeObject *type, const char *msg, int lineno,
;;                 int col, int end_lineno, int end_col) -> rax = 0, always
;;
;; The five fields a SyntaxError carries, all of them.  CPython's spans are not
;; all one character wide and not all forward: "expected 'except' or 'finally'
;; block" ends at column -1, meaning the end of the line, and every "was never
;; closed" ends at 0.  Both are passed through rather than normalised, because
;; a program that reads e.end_offset sees what CPython's would give it.
;; ============================================================================
DEF_FUNC_BARE comp_error_span
    cmp dword [rdi + Comp.err + CompErr.set], 0
    jne .already
    mov [rdi + Comp.err + CompErr.type], rsi
    mov [rdi + Comp.err + CompErr.msg], rdx
    mov [rdi + Comp.err + CompErr.lineno], ecx
    mov [rdi + Comp.err + CompErr.col], r8d
    mov [rdi + Comp.err + CompErr.end_lineno], r9d
    mov [rdi + Comp.err + CompErr.end_col], r10d
    mov dword [rdi + Comp.err + CompErr.set], 1
    xor eax, eax
    cmp dword [rdi + Comp.post_parse], COMP_SYMTAB
    sete al
    mov [rdi + Comp.err + CompErr.bare], eax
.already:
    xor eax, eax
    ret
END_FUNC comp_error_span

;; ============================================================================
;; comp_error_node(Comp *c, uint32_t node, const char *msg) -> rax = 0, always
;;
;; A SyntaxError at a NODE's own span, for the passes that have a node rather
;; than a token (the symbol table and the pattern compiler).  Passing the
;; node's real line lets comp_attach_location include the source line and
;; caret.
;;
;; The node's start is on the node; its end comes from the parallel span
;; table, and an end of -1 means no end was recorded, in which case the span
;; is the single character comp_error gives.
;; ============================================================================
CEN_NODE  equ 8
CEN_MSG   equ 16
CEN_LINE  equ 24
CEN_COL   equ 32
CEN_FRAME equ 40                ; + 1 push = 48, 16-aligned
global comp_error_node
DEF_FUNC comp_error_node, CEN_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - CEN_NODE], rsi
    mov [rbp - CEN_MSG], rdx

    mov rdi, rbx
    mov esi, [rbp - CEN_NODE]
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CEN_LINE], ecx
    mov ecx, [rax + AstNode.col]
    mov [rbp - CEN_COL], ecx

    mov rdi, rbx
    mov esi, [rbp - CEN_NODE]
    call ast_span_at
    mov ecx, [rbp - CEN_LINE]
    mov r8d, [rbp - CEN_COL]
    mov r9d, ecx
    lea r10d, [r8d + 1]
    test rax, rax
    jz .cen_go
    cmp dword [rax + AstSpan.end_lineno], -1
    je .cen_go
    mov r9d, [rax + AstSpan.end_lineno]
    mov r10d, [rax + AstSpan.end_col]
.cen_go:
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    mov rdx, [rbp - CEN_MSG]
    call comp_error_span
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC comp_error_node

;; ============================================================================
;; comp_failed(Comp *c) -> rax = non-zero once an error has been recorded
;; ============================================================================
DEF_FUNC_BARE comp_failed
    mov eax, [rdi + Comp.err + CompErr.set]
    ret
END_FUNC comp_failed


section .data
cds_fn_cache: dq 0
section .text

;; ============================================================================
;; comp_decode_bytes_source(rdi = const char *src, rsi = int64_t len,
;;                          rdx = PyStrObject *filename, rcx = int is_file)
;;   -> rax = 1 if no recoding needed (use original UTF-8 bytes as-is),
;;      rax = owned PyStrObject* if decoded via PEP 263 / BOM,
;;      rax = 0 on error (SyntaxError pending).
;;
;; Fast path scans only the first 3 bytes for a UTF-8 BOM and the first two
;; lines for the ASCII substring "coding:" / "coding=", so ordinary UTF-8
;; files pay zero allocations and zero Python calls.
;; Fails: 0
;; ============================================================================
CDS_SRC    equ 8
CDS_LEN    equ 16
CDS_FILE   equ 24
CDS_ISFILE equ 32
CDS_KW     equ 40
CDS_ARGS   equ 64               ; three Values: bytes, filename, is_file
CDS_FRAME  equ 64               ; + 2 pushes = 80, 16-aligned
global comp_decode_bytes_source
DEF_FUNC comp_decode_bytes_source, CDS_FRAME
    push rbx
    push r12
    mov [rbp - CDS_SRC], rdi
    mov [rbp - CDS_LEN], rsi
    mov [rbp - CDS_FILE], rdx
    mov [rbp - CDS_ISFILE], rcx

    ; Raw source bytes may not contain NUL bytes (matches CPython's
    ; Parser/tokenizer.c, even when non-UTF-8 bytes also appear).
    xor ecx, ecx
.cds_nul_scan:
    cmp rcx, rsi
    jae .cds_nul_ok
    cmp byte [rdi + rcx], 0
    je .cds_has_nul
    inc rcx
    jmp .cds_nul_scan
.cds_has_nul:
    ; Compute 1-based lineno and start of the line containing the NUL byte,
    ; and slice [line_start .. nul_pos) as SyntaxError.text (offset = 0).
    xor r8d, r8d                        ; line_start
    mov r9d, 1                          ; lineno
    xor r10d, r10d
.cds_nul_line:
    cmp r10, rcx
    jae .cds_nul_build
    cmp byte [rdi + r10], 10
    jne .cds_nul_next
    inc r9d
    lea r8, [r10 + 1]
.cds_nul_next:
    inc r10
    jmp .cds_nul_line
.cds_nul_build:
    push r9                             ; [rsp+8] = lineno
    sub rcx, r8
    push rcx                            ; [rsp] = text_len (16-aligned)
    add rdi, r8
    mov rsi, rcx
    call ce_str_utf8_replace
    add rsp, 8
    pop r9                              ; lineno
    push rax                            ; [rsp+8] = text
    push r9                             ; [rsp] = lineno
    mov edi, 6
    call tuple_new
    test rax, rax
    jz .cds_nul_bare
    mov rbx, rax
    mov rdx, [rbx + PyTupleObject.ob_item]
    mov rcx, [rbp - CDS_FILE]
    test rcx, rcx
    jnz .cds_nul_have_fn
    LOAD_NONE rcx
.cds_nul_have_fn:
    INCREF rcx
    mov [rdx], rcx
    pop r9                              ; lineno
    V_PACK_I64 r9, rcx
    mov rdx, [rbx + PyTupleObject.ob_item]
    mov [rdx + 8], r9
    mov [rdx + 32], r9                  ; it ends where it starts
    mov rcx, V_INT(0)
    mov [rdx + 16], rcx
    mov [rdx + 40], rcx
    pop rax                             ; text or 0
    test rax, rax
    jnz .cds_nul_have_txt
    LOAD_NONE rax
    INCREF rax
.cds_nul_have_txt:
    mov [rdx + 24], rax

    mov edi, 2
    call tuple_new
    test rax, rax
    jz .cds_nul_drop_inner
    mov r12, rax
    CSTRING rdi, "source code cannot contain null bytes"
    call str_from_cstr_heap
    mov rdx, [r12 + PyTupleObject.ob_item]
    mov [rdx], rax
    mov [rdx + 8], rbx
    lea rdi, [rel exc_SyntaxError_type]
    mov rsi, rax
    xor edx, edx
    extern exc_new
    call exc_new
    mov rdi, [rax + PyExceptionObject.exc_args]
    mov [rax + PyExceptionObject.exc_args], r12
    push rax
    sub rsp, 8
    test rdi, rdi
    jz .cds_nul_inst
    call obj_decref
.cds_nul_inst:
    add rsp, 8
    pop rdi
    extern exc_install
    call exc_install
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
.cds_nul_drop_inner:
    mov rdi, rbx
    call obj_decref
    jmp .cds_nul_bare_msg
.cds_nul_bare:
    pop r9
    pop rdi
    test rdi, rdi
    jz .cds_nul_bare_msg
    call obj_decref
.cds_nul_bare_msg:
    extern set_exception
    lea rdi, [rel exc_SyntaxError_type]
    CSTRING rsi, "source code cannot contain null bytes"
    call set_exception
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
.cds_nul_ok:

    ; Check UTF-8 BOM (EF BB BF)
    cmp rsi, 3
    jb .cds_scan_lines
    cmp byte [rdi], 0xEF
    jne .cds_scan_lines
    cmp byte [rdi + 1], 0xBB
    jne .cds_scan_lines
    cmp byte [rdi + 2], 0xBF
    je .cds_slow

.cds_scan_lines:
    ; Scan first two lines for "coding:" or "coding=".
    xor ecx, ecx                ; byte index
    xor r8d, r8d                ; newlines seen (0 or 1)
.cds_scan:
    cmp rcx, rsi
    jae .cds_passthrough
    movzx eax, byte [rdi + rcx]
    cmp al, 10
    jne .cds_chk_c
    inc r8d
    cmp r8d, 2
    jae .cds_passthrough
    inc rcx
    jmp .cds_scan
.cds_chk_c:
    cmp al, 'c'
    jne .cds_scan_next
    lea r9, [rcx + 7]
    cmp r9, rsi
    ja .cds_scan_next
    cmp byte [rdi + rcx + 1], 'o'
    jne .cds_scan_next
    cmp byte [rdi + rcx + 2], 'd'
    jne .cds_scan_next
    cmp byte [rdi + rcx + 3], 'i'
    jne .cds_scan_next
    cmp byte [rdi + rcx + 4], 'n'
    jne .cds_scan_next
    cmp byte [rdi + rcx + 5], 'g'
    jne .cds_scan_next
    movzx eax, byte [rdi + rcx + 6]
    cmp al, ':'
    je .cds_slow
    cmp al, '='
    je .cds_slow
.cds_scan_next:
    inc rcx
    jmp .cds_scan

.cds_passthrough:
    ; No BOM and no coding cookie: source defaults to UTF-8.  For real files
    ; (is_file != 0), validate UTF-8 up front so non-UTF-8 files raise
    ; CPython's PEP 263 SyntaxError; in-memory sources let lex.asm and
    ; parse_str.asm validate identifiers/strings while allowing raw bytes in
    ; comments regardless of filename.
    cmp qword [rbp - CDS_ISFILE], 0
    je .cds_utf8_ok
    mov rdi, [rbp - CDS_SRC]
    mov rsi, [rbp - CDS_LEN]
    xor ecx, ecx
.cds_utf8_loop:
    cmp rcx, rsi
    jae .cds_utf8_ok
    movzx eax, byte [rdi + rcx]
    test al, 0x80
    jz .cds_utf8_1
    cmp al, 0xC2
    jb .cds_slow
    cmp al, 0xE0
    jb .cds_utf8_2
    cmp al, 0xF0
    jb .cds_utf8_3
    cmp al, 0xF5
    jae .cds_slow
    ; 4-byte UTF-8
    lea r8, [rcx + 4]
    cmp r8, rsi
    ja .cds_slow
    movzx edx, byte [rdi + rcx + 1]
    mov r9d, edx
    and r9d, 0xC0
    cmp r9d, 0x80
    jne .cds_slow
    cmp al, 0xF0
    jne .cds_u4_hi
    cmp dl, 0x90
    jb .cds_slow
.cds_u4_hi:
    cmp al, 0xF4
    jne .cds_u4_tail
    cmp dl, 0x90
    jae .cds_slow
.cds_u4_tail:
    movzx edx, byte [rdi + rcx + 2]
    and edx, 0xC0
    cmp edx, 0x80
    jne .cds_slow
    movzx edx, byte [rdi + rcx + 3]
    and edx, 0xC0
    cmp edx, 0x80
    jne .cds_slow
    add rcx, 4
    jmp .cds_utf8_loop
.cds_utf8_3:
    lea r8, [rcx + 3]
    cmp r8, rsi
    ja .cds_slow
    movzx edx, byte [rdi + rcx + 1]
    mov r9d, edx
    and r9d, 0xC0
    cmp r9d, 0x80
    jne .cds_slow
    cmp al, 0xE0
    jne .cds_u3_sur
    cmp dl, 0xA0
    jb .cds_slow
.cds_u3_sur:
    cmp al, 0xED
    jne .cds_u3_tail
    cmp dl, 0xA0
    jae .cds_slow
.cds_u3_tail:
    movzx edx, byte [rdi + rcx + 2]
    and edx, 0xC0
    cmp edx, 0x80
    jne .cds_slow
    add rcx, 3
    jmp .cds_utf8_loop
.cds_utf8_2:
    lea r8, [rcx + 2]
    cmp r8, rsi
    ja .cds_slow
    movzx edx, byte [rdi + rcx + 1]
    and edx, 0xC0
    cmp edx, 0x80
    jne .cds_slow
    add rcx, 2
    jmp .cds_utf8_loop
.cds_utf8_1:
    inc rcx
    jmp .cds_utf8_loop
.cds_utf8_ok:
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret

.cds_slow:
    ; If the import system is not up yet (e.g. --selftest-compile), pass through.
    extern builtin_import_obj
    cmp qword [rel builtin_import_obj], 0
    je .cds_passthrough

    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - CDS_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0

    ; Look up and cache _codecs._decode_source
    mov rbx, [rel cds_fn_cache]
    test rbx, rbx
    jnz .cds_have_fn
    CSTRING rdi, "_codecs"
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call import_module          ; err: tested below
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    test rbx, rbx
    jz .cds_fail_restore
    CSTRING rdi, "_decode_source"
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, [rbx + PyModuleObject.mod_dict]
    mov rsi, rax
    call dict_get               ; err: tested below
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    test rbx, rbx
    jz .cds_fail_restore
    mov [rel cds_fn_cache], rbx

.cds_have_fn:
    mov rdi, [rbp - CDS_SRC]
    mov rsi, [rbp - CDS_LEN]
    extern bytes_from_data
    call bytes_from_data
    test rax, rax
    jz .cds_fail_restore
    mov [rbp - CDS_ARGS], rax
    mov rcx, [rbp - CDS_FILE]
    mov [rbp - CDS_ARGS + 8], rcx
    extern bool_true, bool_false
    lea rcx, [rel bool_false]
    cmp qword [rbp - CDS_ISFILE], 0
    je .cds_arg_bool
    lea rcx, [rel bool_true]
.cds_arg_bool:
    mov [rbp - CDS_ARGS + 16], rcx

    mov rdi, rbx
    lea rsi, [rbp - CDS_ARGS]
    mov edx, 3
    call obj_call_n             ; err: 0 propagates SyntaxError
    mov rbx, rax
    mov rdi, [rbp - CDS_ARGS]
    call obj_decref
    mov rcx, [rbp - CDS_KW]
    mov [gs:ThreadState.kw_names_pending], rcx
    mov rax, rbx
    IS_NONE rax                 ; as they are
    jne .cds_answered
    mov eax, 1
.cds_answered:
    pop r12
    pop rbx
    leave
    ret

.cds_fail_restore:
    mov rcx, [rbp - CDS_KW]
    mov [gs:ThreadState.kw_names_pending], rcx
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC comp_decode_bytes_source

;; ============================================================================
;; comp_check_nul_str(rdi = const char *src, rsi = int64_t len) -> eax = 1 ok,
;;   0 with SyntaxError pending
;; Rejects embedded NUL bytes in source strings.
;; Fails: 0
;; ============================================================================
DEF_FUNC comp_check_nul_str, 8
    push rbx
    xor ecx, ecx
.cns_loop:
    cmp rcx, rsi
    jae .cns_ok
    cmp byte [rdi + rcx], 0
    je .cns_bad
    inc rcx
    jmp .cns_loop
.cns_ok:
    mov eax, 1
    pop rbx
    leave
    ret
.cns_bad:
    lea rdi, [rel exc_SyntaxError_type]
    CSTRING rsi, "source code string cannot contain null bytes"
    call set_exception
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC comp_check_nul_str

;; ============================================================================
;; comp_decode_filename(rdi = Value fn) -> rax = owned PyStrObject*, or 0
;; Accepts str/bytes (and subclasses) or an os.PathLike whose __fspath__()
;; returns one. Rejects embedded NUL with ValueError and decodes non-ASCII
;; bytes using UTF-8 with surrogateescape.
;; Fails: 0
;; ============================================================================
CDF_OWN   equ 8
CDF_KW    equ 16
CDF_A0    equ 24                ; _bytes_decode_impl arg[2] ("surrogateescape")
CDF_A1    equ 32                ; _bytes_decode_impl arg[1] ("utf-8")
CDF_A2    equ 40                ; _bytes_decode_impl arg[0] (bytes)
CDF_RES   equ 48
CDF_FRAME equ 56                ; + 1 push = 64, 16-aligned
global comp_decode_filename
DEF_FUNC comp_decode_filename, CDF_FRAME
    push rbx
    mov rbx, rdi
    mov qword [rbp - CDF_OWN], 0

    V_TEST_PTR rbx, rax
    ja .cdf_bad_type
    extern str_type, bytes_type, dunder_call_1
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .cdf_str_borrowed
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .cdf_str_borrowed
    IS_TYPE rax, bytes_type
    je .cdf_from_bytes
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jnz .cdf_from_bytes

    ; Try os.PathLike (__fspath__) once.
    mov rdi, rbx
    CSTRING rsi, "__fspath__"
    call dunder_call_1          ; err: checked via current_exception below
    test rax, rax
    jz .cdf_no_fspath
    mov [rbp - CDF_OWN], rax
    mov rbx, rax
    V_TEST_PTR rbx, rax
    ja .cdf_bad_type
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .cdf_str_owned
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .cdf_str_owned
    lea rcx, [rel bytes_type]
    cmp rax, rcx
    je .cdf_from_bytes
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jnz .cdf_from_bytes
    jmp .cdf_bad_type

.cdf_no_fspath:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .cdf_fail
    jmp .cdf_bad_type

.cdf_str_borrowed:
    ; Reject embedded NUL bytes in str filenames.
    lea rdi, [rbx + PyStrObject.data]
    mov rsi, [rbx + PyStrObject.ob_size]
    xor ecx, ecx
.cdf_sb_nul:
    cmp rcx, rsi
    jae .cdf_ret_str
    cmp byte [rdi + rcx], 0
    je .cdf_nul_err
    inc rcx
    jmp .cdf_sb_nul
.cdf_ret_str:
    INCREF rbx
    mov rax, rbx
    pop rbx
    leave
    ret

.cdf_str_owned:
    lea rdi, [rbx + PyStrObject.data]
    mov rsi, [rbx + PyStrObject.ob_size]
    xor ecx, ecx
.cdf_so_nul:
    cmp rcx, rsi
    jae .cdf_ret_owned_str
    cmp byte [rdi + rcx], 0
    je .cdf_nul_err
    inc rcx
    jmp .cdf_so_nul
.cdf_ret_owned_str:
    mov rax, rbx
    pop rbx
    leave
    ret

.cdf_from_bytes:
    lea rdi, [rbx + PyBytesObject.data]
    mov rsi, [rbx + PyBytesObject.ob_size]
    xor ecx, ecx
    xor edx, edx
.cdf_fb_scan:
    cmp rcx, rsi
    jae .cdf_fb_scanned
    movzx eax, byte [rdi + rcx]
    test eax, eax
    jz .cdf_nul_err
    or edx, eax
    inc rcx
    jmp .cdf_fb_scan
.cdf_fb_scanned:
    test edx, 0x80
    jnz .cdf_fb_nonascii
    call str_new_heap
    mov rbx, rax
    mov rdi, [rbp - CDF_OWN]
    test rdi, rdi
    jz .cdf_fb_done
    call obj_decref
.cdf_fb_done:
    mov rax, rbx
    pop rbx
    leave
    ret

.cdf_fb_nonascii:
    ; Decode non-ASCII bytes filenames with UTF-8 + surrogateescape (fsdecode).
    call bytes_from_data
    test rax, rax
    jz .cdf_fb_fail_own
    mov [rbp - CDF_A2], rax
    CSTRING rdi, "utf-8"
    call str_from_cstr_heap
    mov [rbp - CDF_A1], rax
    CSTRING rdi, "surrogateescape"
    call str_from_cstr_heap
    mov [rbp - CDF_A0], rax

    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - CDF_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0

    lea rdi, [rbp - CDF_A2]
    mov esi, 3
    extern _bytes_decode_impl
    call _bytes_decode_impl     ; err: returned after releasing temporaries
    mov [rbp - CDF_RES], rax

    mov rcx, [rbp - CDF_KW]
    mov [gs:ThreadState.kw_names_pending], rcx

    mov rdi, [rbp - CDF_A2]
    call obj_decref
    mov rdi, [rbp - CDF_A1]
    call obj_decref
    mov rdi, [rbp - CDF_A0]
    call obj_decref
    mov rdi, [rbp - CDF_OWN]
    test rdi, rdi
    jz .cdf_fb_na_ret
    call obj_decref
.cdf_fb_na_ret:
    mov rax, [rbp - CDF_RES]
    pop rbx
    leave
    ret

.cdf_fb_fail_own:
    mov rdi, [rbp - CDF_OWN]
    test rdi, rdi
    jz .cdf_fail
    call obj_decref
    jmp .cdf_fail

.cdf_nul_err:
    mov rdi, [rbp - CDF_OWN]
    test rdi, rdi
    jz .cdf_ne_exc
    call obj_decref
.cdf_ne_exc:
    extern exc_ValueError_type
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "embedded null character"
    call set_exception
    jmp .cdf_fail

.cdf_bad_type:
    CSTRING rdi, `expected str, bytes or os.PathLike object, not \x01`
    mov rsi, rbx
    extern set_type_error_with_name
    call set_type_error_with_name
    mov rdi, [rbp - CDF_OWN]
    test rdi, rdi
    jz .cdf_fail
    call obj_decref
.cdf_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC comp_decode_filename

;; ============================================================================
;; comp_extract_source_buf(rdi = Value src, rsi = int64_t *out_len)
;;   -> rax = const char *ptr (non-NULL), rdx = 0 (str) or 1 (bytes-like)
;;   -> rax = 0, rdx = 0 if not str/bytes-like (no exception set)
;;   -> rax = 0, rdx = -1 if exception is already pending
;; Accepts str (and subclasses) and any bytes-like / tp_as_buffer object.
;; Fails: 0
;; ============================================================================
CESB_LEN   equ 8
CESB_FRAME equ 24           ; + 1 push = 32, 16-aligned
global comp_extract_source_buf
DEF_FUNC comp_extract_source_buf, CESB_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - CESB_LEN], rsi

    V_TEST_PTR rbx, rax
    ja .cesb_not_text
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .cesb_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .cesb_str

    mov rdi, rbx
    extern bytes_like_ptr_len
    call bytes_like_ptr_len
    test ecx, ecx
    jz .cesb_not_text
    mov rdx, [rbp - CESB_LEN]
    mov [rdx], r10
    test rax, rax
    jnz .cesb_bytes_ok
    CSTRING rax, ""
.cesb_bytes_ok:
    mov edx, 1
    pop rbx
    leave
    ret

.cesb_not_text:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret

.cesb_str:
    mov rcx, [rbx + PyStrObject.ob_size]
    mov rdx, [rbp - CESB_LEN]
    mov [rdx], rcx
    lea rax, [rbx + PyStrObject.data]
    xor edx, edx
    pop rbx
    leave
    ret
END_FUNC comp_extract_source_buf

;; ============================================================================
;; find_nonlocal_stmt(rdi = Comp *c, esi = uint32_t node_idx, rdx = PyStrObject *name)
;;   -> eax = AST_NONLOCAL node index in this scope declaring `name`, or 0
;; Recurses into compound statements and blocks within the same scope without
;; descending into nested function/class/lambda scopes.
;; ============================================================================
FNS_NODE  equ 8
FNS_NAME  equ 16
FNS_I     equ 24
FNS_N     equ 32
FNS_FRAME equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL find_nonlocal_stmt, FNS_FRAME
    push rbx
    test esi, esi
    jz .fns_none
    mov rbx, rdi
    mov [rbp - FNS_NODE], rsi
    mov [rbp - FNS_NAME], rdx
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_NONLOCAL
    je .fns_check_nl
    cmp ecx, AST_GLOBAL
    je .fns_check_nl
    cmp ecx, AST_BLOCK
    je .fns_clist
    cmp ecx, AST_HANDLER
    je .fns_clist
    cmp ecx, AST_CASE
    je .fns_clist
    cmp ecx, AST_MATCH
    je .fns_clist
    cmp ecx, AST_IF
    je .fns_bc
    cmp ecx, AST_WHILE
    je .fns_bc
    cmp ecx, AST_FOR
    je .fns_for
    cmp ecx, AST_WITH
    je .fns_bc_clist
    cmp ecx, AST_TRY
    je .fns_try
.fns_none:
    xor eax, eax
    pop rbx
    leave
    ret

.fns_check_nl:
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - FNS_N], rcx
    mov qword [rbp - FNS_I], 0
.fns_nl_loop:
    mov rcx, [rbp - FNS_I]
    cmp rcx, [rbp - FNS_N]
    jae .fns_none
    mov rdi, rbx
    mov rsi, [rbp - FNS_NODE]
    call ast_at
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rbp - FNS_I]
    extern ast_child
    call ast_child
    mov rdi, rbx
    mov esi, eax
    extern ast_obj_at
    call ast_obj_at
    mov rdi, rax
    mov rsi, [rbp - FNS_NAME]
    extern sym_str_eq
    call sym_str_eq
    test eax, eax
    jnz .fns_found_self
    inc qword [rbp - FNS_I]
    jmp .fns_nl_loop
.fns_found_self:
    mov eax, [rbp - FNS_NODE]
    pop rbx
    leave
    ret

.fns_try:
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    mov rdx, [rbp - FNS_NAME]
    call find_nonlocal_stmt
    test eax, eax
    jnz .fns_ret
    mov rdi, rbx
    mov rsi, [rbp - FNS_NODE]
    call ast_at
.fns_bc_clist:
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    mov rdx, [rbp - FNS_NAME]
    call find_nonlocal_stmt
    test eax, eax
    jnz .fns_ret
    mov rdi, rbx
    mov rsi, [rbp - FNS_NODE]
    call ast_at
    mov esi, [rax + AstNode.c]
    mov rdi, rbx
    mov rdx, [rbp - FNS_NAME]
    call find_nonlocal_stmt
    test eax, eax
    jnz .fns_ret
    mov rdi, rbx
    mov rsi, [rbp - FNS_NODE]
    call ast_at
    jmp .fns_clist

.fns_for:
    mov esi, [rax + AstNode.c]
    mov rdi, rbx
    mov rdx, [rbp - FNS_NAME]
    call find_nonlocal_stmt
    test eax, eax
    jnz .fns_ret
    mov rdi, rbx
    mov rsi, [rbp - FNS_NODE]
    call ast_at
    jmp .fns_clist

.fns_bc:
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    mov rdx, [rbp - FNS_NAME]
    call find_nonlocal_stmt
    test eax, eax
    jnz .fns_ret
    mov rdi, rbx
    mov rsi, [rbp - FNS_NODE]
    call ast_at
    mov esi, [rax + AstNode.c]
    mov rdi, rbx
    mov rdx, [rbp - FNS_NAME]
    call find_nonlocal_stmt
    jmp .fns_ret

.fns_clist:
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - FNS_N], rcx
    mov qword [rbp - FNS_I], 0
.fns_cl_loop:
    mov rcx, [rbp - FNS_I]
    cmp rcx, [rbp - FNS_N]
    jae .fns_none
    mov rdi, rbx
    mov rsi, [rbp - FNS_NODE]
    call ast_at
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rbp - FNS_I]
    call ast_child
    mov esi, eax
    mov rdi, rbx
    mov rdx, [rbp - FNS_NAME]
    call find_nonlocal_stmt
    test eax, eax
    jnz .fns_ret
    inc qword [rbp - FNS_I]
    jmp .fns_cl_loop

.fns_ret:
    pop rbx
    leave
    ret
END_FUNC find_nonlocal_stmt

;; ============================================================================
;; comp_error_sym_nonlocal(rdi = Comp *c, rsi = uint32_t scope_idx,
;;                         rdx = PyStrObject *name, rcx = const char *msg)
;;   -> nothing (records SyntaxError spanning the nonlocal statement)
;; ============================================================================
CSN_NAME  equ 8
CSN_MSG   equ 16
CSN_NODE  equ 24
CSN_I     equ 32
CSN_N     equ 40
CSN_FRAME equ 56            ; + 1 push = 64, 16-aligned
global comp_error_sym_nonlocal
DEF_FUNC comp_error_sym_nonlocal, CSN_FRAME
    push rbx
    mov rbx, rdi
    mov dword [rdi + Comp.post_parse], COMP_SYMTAB  ; a nested scope is settled
                                ; late, and what it refuses is no different
    mov [rbp - CSN_NAME], rdx
    mov [rbp - CSN_MSG], rcx

    extern sym_at
    call sym_at
    mov esi, [rax + Scope.node]
    mov [rbp - CSN_NODE], rsi
    test esi, esi
    jz .csn_fallback
    mov rdi, rbx
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CSN_N], rcx
    mov qword [rbp - CSN_I], 0
.csn_loop:
    mov rcx, [rbp - CSN_I]
    cmp rcx, [rbp - CSN_N]
    jae .csn_fallback
    mov rdi, rbx
    mov rsi, [rbp - CSN_NODE]
    call ast_at
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rbp - CSN_I]
    call ast_child
    mov esi, eax
    mov rdi, rbx
    mov rdx, [rbp - CSN_NAME]
    call find_nonlocal_stmt
    test eax, eax
    jnz .csn_have_node
    inc qword [rbp - CSN_I]
    jmp .csn_loop

.csn_have_node:
    mov esi, eax
    mov rdi, rbx
    mov rdx, [rbp - CSN_MSG]
    call comp_error_node
    pop rbx
    leave
    ret

.csn_fallback:
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    mov rdx, [rbp - CSN_MSG]
    xor ecx, ecx
    xor r8d, r8d
    call comp_error
    pop rbx
    leave
    ret
END_FUNC comp_error_sym_nonlocal

;; ============================================================================
;; comp_error_bad_utf8(rdi = Comp *c, rsi = const char *ident_start,
;;                     rdx = const char *bad_ptr, rcx = const char *src_end,
;;                     r8d = lineno, r9d = col) -> nothing
;; Records CPython-exact "(unicode error) 'utf-8' codec can't decode ..."
;; SyntaxError with end_offset = -1 and 4-byte-lead column parity.
;; ============================================================================
CBU_COMP   equ 8
CBU_POS    equ 16
CBU_BAD    equ 24
CBU_REM    equ 32
CBU_LINE   equ 40
CBU_COL    equ 48
CBU_B0     equ 56
CBU_REASON equ 64
CBU_PLURAL equ 72
CBU_MSG    equ 80
CBU_FRAME  equ 88           ; + 1 push = 96, 16-aligned
global comp_error_bad_utf8
DEF_FUNC comp_error_bad_utf8, CBU_FRAME
    push rbx
    mov [rbp - CBU_COMP], rdi
    mov [rbp - CBU_BAD], rdx
    mov [rbp - CBU_LINE], r8d
    mov [rbp - CBU_COL], r9d
    mov rax, rdx
    sub rax, rsi
    mov [rbp - CBU_POS], rax

    ; Measure remaining bytes of this identifier token (matching tokenizer.c)
    mov rax, rdx
    extern cc_table
    lea r10, [rel cc_table]
.cbu_scan:
    cmp rax, rcx
    jae .cbu_scan_done
    movzx r11d, byte [rax]
    test byte [r10 + r11], CC_IDCONT
    jz .cbu_scan_done
    inc rax
    jmp .cbu_scan
.cbu_scan_done:
    sub rax, rdx
    mov [rbp - CBU_REM], rax

    movzx ebx, byte [rdx]
    mov [rbp - CBU_B0], rbx
    mov qword [rbp - CBU_PLURAL], 0

    ; CPython's tokenizer advances col by +1 for a 4-byte lead (0xF0..0xF7)
    ; with at least 4 bytes remaining in the token.
    mov r10d, ebx
    and r10d, 0xf8
    cmp r10d, 0xf0
    jne .cbu_classify
    cmp rax, 4
    jb .cbu_classify
    inc dword [rbp - CBU_COL]

.cbu_classify:
    cmp ebx, 0xc2
    jb .cbu_invalid_start
    cmp ebx, 0xf5
    jae .cbu_invalid_start
    cmp ebx, 0xe0
    jb .cbu_len2
    cmp ebx, 0xf0
    jb .cbu_len3

    ; 4-byte lead (0xF0..0xF4)
    cmp rax, 2
    jb .cbu_eod_1
    movzx r10d, byte [rdx + 1]
    mov r11d, r10d
    and r11d, 0xc0
    cmp r11d, 0x80
    jne .cbu_invalid_cont
    cmp ebx, 0xf0
    jne .cbu_4_chk_f4
    cmp r10d, 0x90
    jb .cbu_invalid_cont
    jmp .cbu_4_b2
.cbu_4_chk_f4:
    cmp ebx, 0xf4
    jne .cbu_4_b2
    cmp r10d, 0x90
    jae .cbu_invalid_cont
.cbu_4_b2:
    cmp rax, 3
    jb .cbu_eod_2
    movzx r10d, byte [rdx + 2]
    and r10d, 0xc0
    cmp r10d, 0x80
    jne .cbu_invalid_cont
    cmp rax, 4
    jb .cbu_eod_3
    jmp .cbu_invalid_cont

.cbu_len3:
    ; 3-byte lead (0xE0..0xEF)
    cmp rax, 2
    jb .cbu_eod_1
    movzx r10d, byte [rdx + 1]
    mov r11d, r10d
    and r11d, 0xc0
    cmp r11d, 0x80
    jne .cbu_invalid_cont
    cmp ebx, 0xe0
    jne .cbu_3_chk_ed
    cmp r10d, 0xa0
    jb .cbu_invalid_cont
    jmp .cbu_3_b2
.cbu_3_chk_ed:
    cmp ebx, 0xed
    jne .cbu_3_b2
    cmp r10d, 0xa0
    jae .cbu_invalid_cont
.cbu_3_b2:
    cmp rax, 3
    jb .cbu_eod_2
    jmp .cbu_invalid_cont

.cbu_len2:
    ; 2-byte lead (0xC2..0xDF)
    cmp rax, 2
    jb .cbu_eod_1
    jmp .cbu_invalid_cont

.cbu_invalid_start:
    CSTRING r10, "invalid start byte"
    jmp .cbu_have_reason
.cbu_invalid_cont:
    CSTRING r10, "invalid continuation byte"
    jmp .cbu_have_reason
.cbu_eod_3:
    mov qword [rbp - CBU_PLURAL], 2
    jmp .cbu_eod_msg
.cbu_eod_2:
    mov qword [rbp - CBU_PLURAL], 1
.cbu_eod_1:
.cbu_eod_msg:
    CSTRING r10, "unexpected end of data"

.cbu_have_reason:
    mov [rbp - CBU_REASON], r10
    call comp_msg_start
    mov [rbp - CBU_MSG], rax
    mov rdi, rax
    cmp qword [rbp - CBU_PLURAL], 0
    jne .cbu_fmt_plural

    CSTRING rsi, "(unicode error) 'utf-8' codec can't decode byte 0x"
    call comp_msg_cstr
    mov rdi, rax
    mov esi, [rbp - CBU_B0]
    call comp_msg_hex2
    mov rdi, rax
    CSTRING rsi, " in position "
    call comp_msg_cstr
    mov rdi, rax
    mov rsi, [rbp - CBU_POS]
    call comp_msg_i64
    jmp .cbu_fmt_tail

.cbu_fmt_plural:
    CSTRING rsi, "(unicode error) 'utf-8' codec can't decode bytes in position "
    call comp_msg_cstr
    mov rdi, rax
    mov rsi, [rbp - CBU_POS]
    call comp_msg_i64
    mov rdi, rax
    CSTRING rsi, "-"
    call comp_msg_cstr
    mov rdi, rax
    mov rsi, [rbp - CBU_POS]
    add rsi, [rbp - CBU_PLURAL]
    call comp_msg_i64

.cbu_fmt_tail:
    mov rdi, rax
    CSTRING rsi, ": "
    call comp_msg_cstr
    mov rdi, rax
    mov rsi, [rbp - CBU_REASON]
    call comp_msg_cstr

    mov rdi, [rbp - CBU_COMP]
    lea rsi, [rel exc_SyntaxError_type]
    mov rdx, [rbp - CBU_MSG]
    mov ecx, [rbp - CBU_LINE]
    mov r8d, [rbp - CBU_COL]
    mov r9d, ecx
    mov r10d, -2                        ; end_offset = -1
    call comp_error_span
    pop rbx
    leave
    ret
END_FUNC comp_error_bad_utf8
