; pyo/str_mod.asm - the `%` operator, for str and for bytes
;
; Format-directive scanner and formatter entered through str's nb_remainder
; slot (str_mod) and bytes_mod.

%include "macros.inc"
%include "object.inc"

extern dict_get
extern ap_malloc
extern ap_free
extern bool_true
extern int_to_i64
extern int_unwrap
extern exc_TypeError_type
extern exc_OverflowError_type
extern str_type

extern str_new_heap
section .rodata
; The conversion characters `%` accepts, in CPython's order.  %b is bytes'
; alone; everything else is common to both.
sm_convs:       db "diouxXeEfFgGcrsa%", 0
sm_convs_bytes: db "diouxXeEfFgGcrsab%", 0

section .bss
; The "unsupported format character" message, built in place.

section .text
;; ============================================================================
;; str_mod(PyStrObject *fmt, PyObject *args) -> PyStrObject*
;; nb_remainder: implements "fmt % args" string formatting
;; Handles: %s, %d, %i, %r, %f, %%
;; args can be a single value or a tuple
;; ============================================================================
extern obj_str
extern int_type
extern exc_ValueError_type
extern obj_repr
extern tuple_type
extern dict_type
extern obj_decref

; str_mod stack offsets
SM_FMT     equ 8
SM_ARGS    equ 16
SM_BUF     equ 24
SM_CAP     equ 32
SM_ISTUPLE equ 40
SM_NARGS   equ 48
SM_ATAG    equ 56
SM_KEYVAL  equ 64        ; value picked out by a %(name)s mapping key, or 0
SM_HASKEY  equ 72
SM_SPECST  equ 80        ; start of the flags/width/precision text
SM_POS     equ 88        ; input position, across calls
SM_SPEC    equ 128       ; 40 bytes of translated format spec, [rbp-128, rbp-88)
SM_CONV    equ 136
SM_SPECOBJ equ 144
SM_VALUE   equ 152
SM_PIECE   equ 160
SM_OWNVAL  equ 168
SM_ISMAP   equ 176       ; the right operand is a mapping: %(name)s, no arity check
SM_SPECCH  equ 184       ; the conversion as format() spells it: i and u are d
SM_ISBYTES equ 192       ; formatting a BYTES: %s means bytes, %r means b'x'
; Once "report by returning 0 rather than by raising", which only bytes_mod
; could ask for.  Every failure is returned now; the slot is kept so the
; frame does not move.
SM_NORAISE equ 248
SM_KEYOBJ  equ 200       ; the %(name)s key, for the message when it is missing
SM_STARW   equ 208       ; a '*' width taken from the argument list
SM_STARWON equ 216       ; ...and whether there was one
SM_STARP   equ 224       ; a '*' precision, likewise
SM_STARPON equ 232
SM_SAWDOT  equ 240       ; the spec copier's cursor has passed the '.'
SM_SAVERSP equ 264       ; .sm_ensure_cap's saved rsp; see the note there
SM_ARMPOS  equ 256       ; a plain arm's input position, read back at its end
SM_ARMSTR  equ 272       ; .sm_copy_str's converted str, released at its end
SM_INLINE_CAP equ 256    ; inline stack output buffer size (spills to heap on grow)
SM_INLINE_BUF equ 536    ; [rbp - 536 .. rbp - 280): 256-byte inline output buffer
SM_FRAME   equ 536          ; + 5 pushes = 576, 16-aligned; the five pushes
                            ; are mid-body, which is why lint cannot see them

;; str_mod(rdi = the format, a Value; rsi = the argument, a Value)
;;   -> (rax = the formatted str, rdx = heap ptr), or (0, 0) with the
;;      exception pending
;; Fails: 0?
;;
;; str_mod is the nb_remainder slot.  str_mod_impl is shared with bytes_mod
;; (rdx = 1), converting each argument per directive: for bytes, %s requires
;; bytes-like, %r formats ascii/bytes repr, %b is enabled, and %c takes a
;; single byte.
DEF_FUNC_BARE str_mod
    xor ecx, ecx                ; unused now: every caller is answered 0
    xor edx, edx
    jmp str_mod_impl
END_FUNC str_mod

;; ============================================================================
;; str_mod_impl(rdi = the format, a Value; rsi = the argument, a Value;
;;              rcx = unused, rdx = 1 for a bytes format)
;;   -> (rax = the formatted object, rdx = heap ptr), or (0, 0) with the
;;      exception pending
;; Fails: 0?
;; ============================================================================
global str_mod_impl
DEF_FUNC str_mod_impl, SM_FRAME   ; lint: pushes=5
    mov [rbp-SM_ISBYTES], rdx
    mov [rbp-SM_NORAISE], rcx
    BINOP_REQUIRE_LEFT str_type, TYPE_FLAG_STR_SUBCLASS, 1
    ; Stack layout:
    ; [rbp-SM_FMT]     = fmt string
    ; [rbp-SM_ARGS]    = args (single Value or tuple)
    ; [rbp-SM_BUF]     = heap buffer ptr
    ; [rbp-SM_CAP]     = buffer capacity
    ; [rbp-SM_ISTUPLE] = is_tuple (bool)
    ; [rbp-SM_NARGS]   = nargs (int)
    ; r13 = buffer ptr, r14 = output pos, r15 = arg index

    push rbx
    push r12
    push r13
    push r14
    push r15

    mov qword [rbp-SM_SPECOBJ], 0   ; what the error exit gives back, when
    mov qword [rbp-SM_OWNVAL], 0    ; a directive was part way through
    mov [rbp-SM_FMT], rdi      ; fmt
    mov [rbp-SM_ARGS], rsi     ; args (Value)

    ; Determine if args is a tuple
    mov qword [rbp-SM_ISTUPLE], 0  ; is_tuple = false
    mov qword [rbp-SM_ISMAP], 0
    mov qword [rbp-SM_NARGS], 1   ; nargs = 1 (single value)
    V_TEST_PTR rsi, rcx
    ja .sm_not_tuple            ; non-heap → single value (SmallInt/Float/Bool/None)
    ; A mapping is addressed by key, so it has no argument count to check.
    ; CPython's test is PyMapping_Check -- anything with an mp_subscript --
    ; and not just a dict, which is why `"ab" % [1, 2]` is 'ab' there and was
    ; a TypeError here.  A tuple is excluded below (it is the argument list),
    ; and a str is excluded here (it is a single value).
    mov rax, [rsi + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, .sm_map_check
    jmp .sm_not_map
.sm_map_check:
    ; A tuple has an mp_subscript too, and it is the argument list rather than
    ; a mapping -- treating one as a mapping skipped the arity check, so
    ; `"%s" % ("a", "b")` quietly formatted the first and dropped the second.
    mov rax, [rsi + PyObject.ob_type]
    REQUIRE_TUPLE_TYPE rax, rcx, .sm_map_not_tuple
    jmp .sm_not_map
.sm_map_not_tuple:
    ; In a BYTES format a bytes or bytearray argument is a single value, not a
    ; mapping, exactly as a str is for a str format.  Both have an
    ; mp_subscript, so without this b"ab" % b"cd" skipped the arity check and
    ; answered b'ab' instead of saying the argument was never converted.
    cmp qword [rbp-SM_ISBYTES], 0
    je .sm_map_not_bytes
    mov rdi, rsi
    extern bytes_mod_is_byteslike
    call bytes_mod_is_byteslike
    mov rsi, [rbp-SM_ARGS]
    test eax, eax
    jnz .sm_not_map
.sm_map_not_bytes:
    mov rax, [rsi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .sm_not_map
    cmp qword [rax + PyMappingMethods.mp_subscript], 0
    je .sm_not_map
    mov qword [rbp-SM_ISMAP], 1
.sm_not_map:
    mov rsi, [rbp-SM_ARGS]
    mov rcx, [rbp-SM_ATAG]
    ; A tuple SUBCLASS is a tuple here.  The exact-type test this replaces took
    ; one for a single value, so `'(x=%r, y=%r)' % self` -- which is what
    ; collections.namedtuple's __repr__ is -- read one argument for two
    ; conversions and walked off the end of the list.
    mov rax, [rsi + PyObject.ob_type]
    REQUIRE_TUPLE_TYPE rax, rcx, .sm_not_tuple
    mov qword [rbp-SM_ISTUPLE], 1  ; is_tuple = true
    mov rax, [rsi + PyTupleObject.ob_size]
    mov [rbp-SM_NARGS], rax    ; nargs = tuple size
.sm_not_tuple:

    ; Start in the 256-byte inline stack buffer; .sm_ensure_cap spills to the
    ; heap on demand (and sets SM_BUF != 0 so exits free only heap buffers).
    extern ap_realloc
    extern ap_memcpy
    lea r13, [rbp - SM_INLINE_BUF]
    mov qword [rbp-SM_BUF], 0
    mov qword [rbp-SM_CAP], SM_INLINE_CAP
    xor r14d, r14d             ; r14 = output pos
    xor r15d, r15d             ; r15 = arg index
    mov qword [rbp-SM_HASKEY], 0
    mov qword [rbp-SM_KEYVAL], 0

    ; Walk format string
    mov rbx, [rbp-SM_FMT]     ; fmt string
    mov r12, [rbx + PyStrObject.ob_size]  ; fmt length
    lea rbx, [rbx + PyStrObject.data]     ; fmt data
    xor ecx, ecx               ; input pos

.sm_loop:
    cmp rcx, r12
    jge .sm_done

    movzx eax, byte [rbx + rcx]
    cmp al, '%'
    je .sm_format
    ; Copy literal run inline while room remains (keeps 1 byte for trailing NUL)
    mov rdx, [rbp-SM_CAP]
    dec rdx
.sm_lit_loop:
    cmp r14, rdx
    jae .sm_lit_grow
    mov [r13 + r14], al
    inc r14
    inc rcx
    cmp rcx, r12
    jge .sm_done
    movzx eax, byte [rbx + rcx]
    cmp al, '%'
    jne .sm_lit_loop
    jmp .sm_format
.sm_lit_grow:
    push rcx
    lea rdi, [r14 + 2]          ; room for this char + trailing NUL (matches SM_CAP - 1)
    call .sm_ensure_cap
    pop rcx
    jmp .sm_loop

.sm_format:
    ; '%' found — skip optional format spec, then dispatch on conversion char
    ; Format: %[flags][width][.precision]conversion
    ; Flags: -, +, 0, #, space
    ; Width: digits
    ; Precision: . followed by digits
    inc rcx
    cmp rcx, r12
    jge .sm_incomplete_format

    ; `%%` is a literal percent, and CPython recognises it HERE -- before any
    ; flag, width or precision has been read.  A '%' that turns up as the
    ; conversion letter AFTER them, as in "%.2%", is neither a literal nor a
    ; conversion: CPython calls it an unsupported format character, and this
    ; echoed a percent sign and carried on.
    cmp byte [rbx + rcx], '%'
    jne .sm_not_literal_pct
    push rcx
    lea rdi, [r14 + 1]
    call .sm_ensure_cap
    pop rcx
    mov byte [r13 + r14], '%'
    inc r14
    inc rcx
    jmp .sm_loop
.sm_not_literal_pct:

    ; %(name)s -- a mapping key.  This was never parsed, so the whole
    ; directive was copied through and "%(a)s" % {"a": 1} returned itself.
    mov qword [rbp-SM_HASKEY], 0
    cmp byte [rbx + rcx], '('
    jne .sm_mark_spec
    cmp qword [rbp-SM_ISMAP], 0
    je .sm_need_mapping
    inc rcx
    mov r8, rcx                     ; start of the key
    mov r9d, 1                      ; nested parenthesis depth
.sm_key_scan:
    cmp rcx, r12
    jge .sm_key_unterminated
    movzx eax, byte [rbx + rcx]
    cmp al, '('
    jne .sm_key_chk_close
    inc r9d
    inc rcx
    jmp .sm_key_scan
.sm_key_chk_close:
    cmp al, ')'
    jne .sm_key_next
    dec r9d
    jz .sm_key_end
.sm_key_next:
    inc rcx
    jmp .sm_key_scan
.sm_key_end:
    ; Build the key string and look it up in the mapping.
    push rcx
    push r8
    lea rdi, [rbx + r8]
    mov rsi, rcx
    sub rsi, r8
    call str_new_heap
    pop r8
    pop rcx
    ; A BYTES format is keyed by BYTES.  The format was decoded to a str to be
    ; scanned, so the key comes out of that str and has to go back -- without
    ; which b"%(a)s" % {b"a": b"x"} looked up "a" in a dict that has b"a".
    cmp qword [rbp-SM_ISBYTES], 0
    je .sm_key_have
    push rcx
    push rax
    mov rdi, rax
    extern bytes_latin1_from_str
    call bytes_latin1_from_str
    pop rdi
    push rax
    call obj_decref                 ; the str key
    pop rax
    pop rcx
.sm_key_have:
    push rcx
    push rax
    mov [rbp-SM_KEYOBJ], rax        ; the key, ours to release
    mov rdi, [rbp-SM_ARGS]
    mov rsi, rax
    call str_mod_subscript
    ERR_PENDING .sm_key_raised
    mov r9, rax
    pop rdi
    pop rcx
    ; Release the key only once the lookup has answered: the error path names
    ; it in the exception, and freeing it first left that reading freed memory.
    test r9, r9
    jz .sm_key_error
    push rcx
    push r9
    call obj_decref
    mov rdi, [rbp-SM_KEYVAL]
    XDECREF_V rdi, rdx
    pop r9
    pop rcx
    mov [rbp-SM_KEYVAL], r9
    mov qword [rbp-SM_HASKEY], 1
    inc rcx                         ; step past ')'

.sm_mark_spec:
    mov qword [rbp-SM_STARWON], 0
    mov qword [rbp-SM_STARPON], 0
    ; Record where flags start before entering the .sm_skip_flags loop (which
    ; .sm_skip_one jumps back to per flag).
    mov [rbp-SM_SPECST], rcx

.sm_skip_flags:
    movzx eax, byte [rbx + rcx]
    cmp al, '-'
    je .sm_skip_one
    cmp al, '+'
    je .sm_skip_one
    cmp al, '0'
    je .sm_skip_one
    cmp al, '#'
    je .sm_skip_one
    cmp al, ' '
    jne .sm_first_of_width
.sm_skip_one:
    inc rcx
    cmp rcx, r12
    jge .sm_incomplete_format
    jmp .sm_skip_flags

.sm_first_of_width:
    cmp al, '*'
    je .sm_star_width
.sm_skip_width:
    movzx eax, byte [rbx + rcx]
    cmp al, '0'
    jb .sm_check_dot
    cmp al, '9'
    ja .sm_check_dot
    inc rcx
    cmp rcx, r12
    jge .sm_incomplete_format
    jmp .sm_skip_width

.sm_check_dot:
    cmp al, '.'
    jne .sm_dispatch
    inc rcx                    ; skip '.'
    cmp rcx, r12
    jge .sm_incomplete_format
    cmp byte [rbx + rcx], '*'
    je .sm_star_prec
.sm_skip_prec:
    movzx eax, byte [rbx + rcx]
    cmp al, '0'
    jb .sm_dispatch
    cmp al, '9'
    ja .sm_dispatch
    inc rcx
    cmp rcx, r12
    jge .sm_incomplete_format
    jmp .sm_skip_prec

;; "%*d" % (6, 42) and "%.*g" % (3, x): the width, the precision or both come
;; from the argument list.  The whole family was unhandled -- '*' is not a
;; flag, not a digit and not '.', so the scanner stopped there, the conversion
;; went out with no width, and the width argument was still sitting in the
;; tuple when the arity check ran.  What that reported was "not all arguments
;; converted during string formatting", which names neither the directive nor
;; the reason.
.sm_star_width:
    mov [rbp-SM_ARMPOS], rcx
    call .sm_get_arg            ; rax = Value
    call .sm_star_to_i64
    mov rcx, [rbp-SM_ARMPOS]
    mov [rbp-SM_STARW], rax
    mov qword [rbp-SM_STARWON], 1
    inc rcx
    cmp rcx, r12
    jge .sm_incomplete_format
    movzx eax, byte [rbx + rcx] ; .sm_check_dot reads the character in al
    jmp .sm_check_dot

.sm_star_prec:
    mov [rbp-SM_ARMPOS], rcx
    call .sm_get_arg
    call .sm_star_to_i64
    mov rcx, [rbp-SM_ARMPOS]
    ; A negative precision is no precision at all -- CPython's
    ; "%.*g" % (-1, 1.5) is "%.0g" % 1.5, which is '2'.
    test rax, rax
    jns .sm_star_prec_pos
    xor eax, eax
    jmp .sm_star_prec_keep
.sm_star_prec_pos:
    ; CPython's precision is a C int, and a '*' one is converted straight to
    ; one -- so an int too big for it is an OverflowError here, and not the
    ; ValueError the spec parser would give the same number written out.
    cmp rax, 0x7FFFFFFF     ; rcx is the scan position here, so no scratch
    ja .sm_prec_overflow
.sm_star_prec_keep:
    mov [rbp-SM_STARP], rax
    mov qword [rbp-SM_STARPON], 1
    inc rcx
    cmp rcx, r12
    jge .sm_incomplete_format
    jmp .sm_dispatch

;; .sm_star_to_i64(rax = Value) -> rax = the number
;; CPython takes an int and nothing else here -- not a float, and not even an
;; object with __index__ -- and says "* wants int".
.sm_star_to_i64:
    push rcx
    mov rdi, rax
    call int_unwrap             ; rdi, edx: INT_KIND_I64 / INT_KIND_GMP / INT_KIND_NONE
    test edx, edx
    jz .sm_star_bad
    cmp edx, INT_KIND_I64
    jne .sm_star_big
    mov rax, rdi
    pop rcx
    ret
.sm_star_big:
    ; A '*' width or precision outside signed 64-bit raises OverflowError.
    push rdi
    sub rsp, 8
    extern int_fits_i64
    call int_fits_i64
    add rsp, 8
    pop rdi
    test eax, eax
    jz .sm_prec_overflow
    call int_to_i64
    pop rcx
    ret
.sm_star_bad:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "* wants int"
    jmp .sm_error

.sm_prec_overflow:
    lea rdi, [rel exc_OverflowError_type]
    CSTRING rsi, "Python int too large to convert to C int"
    jmp .sm_error

.sm_dispatch:
    ; Skip one optional C length modifier ('h', 'l', 'L'), which CPython accepts
    ; and ignores before the conversion character (e.g. "%3ld" % 42 -> " 42").
    movzx eax, byte [rbx + rcx]
    cmp al, 'h'
    je .sm_eat_lenmod
    cmp al, 'l'
    je .sm_eat_lenmod
    cmp al, 'L'
    jne .sm_after_lenmod
.sm_eat_lenmod:
    inc rcx
    cmp rcx, r12
    jge .sm_incomplete_format
.sm_after_lenmod:
    ; In bytes mode every conversion takes the spec path, so the argument is
    ; converted in exactly one place.  %% is not a conversion and takes no
    ; argument, so it stays where it was.
    cmp qword [rbp-SM_ISBYTES], 0
    je .sm_dispatch_str
    movzx eax, byte [rbx + rcx]
    cmp al, '%'
    jne .sm_use_spec
    jmp .sm_dispatch_plain
.sm_dispatch_str:
    ; A '%' reaching here is not literal `%%` (handled at directive entry
    ; before flags/width/precision): "%.2%" is an invalid conversion in CPython.
    movzx eax, byte [rbx + rcx]
    cmp al, '%'
    jne .sm_dispatch_spec_check
    mov rsi, rcx
    jmp .sm_bad_conv
.sm_dispatch_spec_check:
    ; Directives with flags, width, or precision go through the format-spec
    ; engine; bare %s or %d takes the direct path below.
    mov rax, [rbp-SM_SPECST]
    cmp rax, rcx
    jne .sm_use_spec
    ; %X, %x (including heap ints), %o, and %b all go through the spec engine.
    movzx eax, byte [rbx + rcx]
    cmp al, 'X'
    je .sm_use_spec
    cmp al, 'x'
    je .sm_use_spec
    cmp al, 'o'
    je .sm_use_spec
    cmp al, 'b'
    je .sm_use_spec
    ; %e, %E, %f, %F, %g, and %G also go through the spec engine for CPython
    ; precision defaults (e.g. "%f" % 1.5 -> "1.500000").
    cmp al, 'e'
    je .sm_use_spec
    cmp al, 'E'
    je .sm_use_spec
    cmp al, 'f'
    je .sm_use_spec
    cmp al, 'F'
    je .sm_use_spec
    cmp al, 'g'
    je .sm_use_spec
    cmp al, 'G'
    je .sm_use_spec
    ; d, i and u too, so that one place checks the argument against the
    ; conversion.  The direct path below could not: it formatted whatever it
    ; was handed, which is how "%d" % "x" came to answer 'x'.
    cmp al, 'd'
    je .sm_use_spec
    cmp al, 'i'
    je .sm_use_spec
    cmp al, 'u'
    je .sm_use_spec
    ; %a and %c had no handler at all: the dispatcher's unknown-conversion arm
    ; printed them literally and consumed no argument, so "%c" % (65,) came
    ; back as "%c" and then complained that an argument was left over.
    cmp al, 'a'
    je .sm_use_spec
    cmp al, 'c'
    je .sm_use_spec
    jmp .sm_dispatch_plain
.sm_use_spec:
    mov [rbp-SM_POS], rcx

    ; --- a bare %d, with nothing else to say ------------------------------
    ; Far and away the commonest directive, and it went through the whole
    ; format-spec machinery: a spec string assembled character by character
    ; and handed to format_apply_spec.  `"%s-%d" % ("abc", i)` cost four
    ; mallocs, and callgrind put str_mod_impl and format_apply_spec together
    ; at 19% of a loop of them.
    ;
    ; With no flags, no width and no precision there is nothing for a spec to
    ; say and int.__str__ is the whole answer.  What the spec path is really
    ; here for is the TYPE check -- %d was routed through it because the
    ; direct arm formatted whatever it was handed, and `"%d" % "x"` answered
    ; 'x'.  So the argument is fetched and inspected, and anything that is not
    ; an exact int is put back and goes the long way.
    ;
    ; A mapping key is excluded rather than handled: .sm_get_arg clears
    ; SM_HASKEY on its way past, so putting that argument back would take
    ; more than a `dec`.
    movzx eax, byte [rbx + rcx]
    cmp al, 'd'
    je .sm_bare_d_try
    cmp al, 'i'
    je .sm_bare_d_try
    cmp al, 'u'
    jne .sm_spec_general
.sm_bare_d_try:
    cmp qword [rbp-SM_HASKEY], 0
    jne .sm_spec_general
    mov rax, [rbp-SM_SPECST]
    cmp rax, rcx
    jne .sm_spec_general        ; flags, a width or a precision: not bare
    call .sm_get_arg            ; rax = Value, r15 advanced
    V_IS_INT rax, rdx
    jae .sm_bare_d_imm
    V_TEST_PTR rax, rdx
    ja .sm_bare_d_decline
    mov rcx, [rax + PyObject.ob_type]
    lea r8, [rel int_type]
    cmp rcx, r8
    jne .sm_bare_d_decline      ; a bool, an int subclass, anything else
.sm_bare_d_ok:
    mov rcx, [rbp-SM_POS]
    inc rcx                     ; past the conversion character
    mov [rbp-SM_ARMPOS], rcx    ; .sm_copy_str reads the input position back
    mov rdi, rax
    call obj_str                ; err: 0 checked at shared join label (int.__str__ = int_repr)
    jmp .sm_copy_str

.sm_bare_d_imm:
    ; Format immediate int directly into output buffer (no temp PyStrObject).
    mov rcx, [rbp-SM_POS]
    inc rcx
    mov [rbp-SM_ARMPOS], rcx
    V_TO_I64 rax
    lea rdi, [r14 + 22]         ; max 20 chars + NUL
    cmp rdi, [rbp-SM_CAP]
    jbe .sm_imm_d_fit
    push rax
    sub rsp, 8
    call .sm_ensure_cap
    add rsp, 8
    pop rax
.sm_imm_d_fit:
    test rax, rax
    jns .sm_imm_d_pos
    mov byte [r13 + r14], '-'
    inc r14
    neg rax                     ; immediate |n| < 2^50, cannot overflow
.sm_imm_d_pos:
    cmp rax, 9
    ja .sm_imm_d_multi
    add al, '0'
    mov [r13 + r14], al
    inc r14
    mov rcx, [rbp-SM_ARMPOS]
    jmp .sm_loop
.sm_imm_d_multi:
    ; Reuse SM_SPEC scratch [rbp-SM_SPEC..rbp-SM_SPEC+40) to reverse digits.
    lea rsi, [rbp - SM_SPEC + 31]
    mov rcx, 0xFFFFFFFF
    cmp rax, rcx
    jbe .sm_imm_d_u32_setup
    mov r8d, 10
.sm_imm_d_u64:
    xor edx, edx
    div r8
    add dl, '0'
    mov [rsi], dl
    dec rsi
    cmp rax, rcx
    ja .sm_imm_d_u64
.sm_imm_d_u32_setup:
    mov r9d, 0xCCCCCCCD
.sm_imm_d_u32:
    mov rdx, rax
    imul rdx, r9
    shr rdx, 35
    lea r8d, [rdx + rdx*4]
    add r8d, r8d
    sub eax, r8d
    add al, '0'
    mov [rsi], al
    dec rsi
    mov eax, edx
    test eax, eax
    jnz .sm_imm_d_u32
    inc rsi
    lea rcx, [rbp - SM_SPEC + 32]
.sm_imm_d_copy:
    mov al, [rsi]
    mov [r13 + r14], al
    inc r14
    inc rsi
    cmp rsi, rcx
    jb .sm_imm_d_copy
    mov rcx, [rbp-SM_ARMPOS]
    jmp .sm_loop
.sm_bare_d_decline:
    dec r15                     ; put the argument back
    mov rcx, [rbp-SM_POS]

.sm_spec_general:
    ; .sm_spec_conv is laid out for an entry with rsp 16-aligned (its pushes
    ; and scratch areas pair up from there), so the return address is padded.
    sub rsp, 8
    call .sm_spec_conv
    add rsp, 8
    mov rcx, [rbp-SM_POS]
    jmp .sm_loop

.sm_dispatch_plain:
    movzx eax, byte [rbx + rcx]
    inc rcx                    ; consume conversion char

    cmp al, 's'
    je .sm_str
    cmp al, 'd'
    je .sm_int
    cmp al, 'i'
    je .sm_int
    cmp al, 'r'
    je .sm_repr
    cmp al, 'f'
    je .sm_str                 ; %f: use str() for now (float.__str__)
    cmp al, 'x'
    je .sm_hex
    ; Unknown: CPython raises rather than echoing it.
    movzx edi, al
    lea rsi, [rcx - 1]
    jmp .sm_bad_conv

.sm_str:
    ; Get next arg
    mov [rbp-SM_ARMPOS], rcx
    call .sm_get_arg
    ; Direct copy for exact str without obj_str / INCREF / DECREF round-trip.
    V_TEST_PTR rax, rdx
    ja .sm_str_call
    IS_OBJ_TYPE rax, str_type
    jne .sm_str_call
    mov rcx, [rax + PyStrObject.ob_size]
    test rcx, rcx
    jz .sm_str_done
    lea rsi, [rax + PyStrObject.data]
    lea rdi, [r14 + rcx + 1]
    cmp rdi, [rbp-SM_CAP]
    jbe .sm_str_copy_fit
    push rcx
    push rsi
    call .sm_ensure_cap
    pop rsi
    pop rcx
.sm_str_copy_fit:
    xor edx, edx
.sm_str_copy_loop:
    mov al, [rsi + rdx]
    mov [r13 + r14], al
    inc r14
    inc rdx
    cmp rdx, rcx
    jb .sm_str_copy_loop
.sm_str_done:
    mov rcx, [rbp-SM_ARMPOS]
    jmp .sm_loop
.sm_str_call:
    mov rdi, rax
    call obj_str                ; err: 0 checked below
    ; rax = str result
    jmp .sm_copy_str

.sm_int:
    mov [rbp-SM_ARMPOS], rcx
    call .sm_get_arg
    ; If bool singleton, convert to int immediate 0/1 so we get "0"/"1" not "False"/"True"
    V_TEST_PTR rax, rdx
    ja .sm_int_go
    mov rcx, [rax + PyObject.ob_type]
    extern bool_type
    lea r8, [rel bool_type]
    cmp rcx, r8
    jne .sm_int_go
    ; bool singleton → extract 0/1 by comparing with bool_true
    lea rcx, [rel bool_true]
    xor edi, edi
    cmp rax, rcx
    sete dil                   ; rdi = 1 if True, 0 if False
    mov rax, rdi
    V_PACK_I64 rax, rdx
.sm_int_go:
    mov rdi, rax
    call obj_str               ; err: 0 checked at shared join label (int.__str__ = int_repr)
    jmp .sm_copy_str

.sm_repr:
    mov [rbp-SM_ARMPOS], rcx
    call .sm_get_arg
    mov rdi, rax
    call obj_repr               ; err: 0 checked below
    jmp .sm_copy_str

.sm_hex:
    ; %x: format integer as lowercase hex
    mov [rbp-SM_ARMPOS], rcx
    call .sm_get_arg
    ; Handle bool singletons
    V_TEST_PTR rax, rdx
    ja .sm_hex_go
    mov rcx, [rax + PyObject.ob_type]
    lea r8, [rel bool_type]
    cmp rcx, r8
    jne .sm_hex_go
    lea rcx, [rel bool_true]
    xor edi, edi
    cmp rax, rcx
    sete dil
    mov rax, rdi
    V_PACK_I64 rax, rdx
.sm_hex_go:
    ; Only handle immediate ints for now
    V_IS_INT rax, rdx
    jb .sm_hex_zero
    V_TO_I64 rax
    mov rdi, rax               ; value
    ; Format into stack buffer (max 16 hex digits + null)
    sub rsp, 24                ; temp buffer
    mov rsi, rsp
    call .sm_format_hex        ; rsi = buffer, returns length in rax
    ; Copy result to output
    mov rcx, rax               ; length
    mov rsi, rsp               ; buffer
    lea rdi, [r14 + rcx + 1]
    push rcx
    push rsi
    call .sm_ensure_cap
    pop rsi
    pop rcx
    xor edx, edx
.sm_hex_copy:
    cmp rdx, rcx
    jge .sm_hex_done
    movzx eax, byte [rsi + rdx]
    mov [r13 + r14], al
    inc r14
    inc rdx
    jmp .sm_hex_copy
.sm_hex_done:
    add rsp, 24
    mov rcx, [rbp-SM_ARMPOS]
    jmp .sm_loop

.sm_hex_zero:
    ; Non-SmallInt: just output "0"
    lea rdi, [r14 + 2]
    call .sm_ensure_cap
    mov byte [r13 + r14], '0'
    inc r14
    mov rcx, [rbp-SM_ARMPOS]
    jmp .sm_loop

; .sm_format_hex: format unsigned int rdi as hex into buffer rsi
; Returns length in rax. Buffer must be >= 17 bytes.
.sm_format_hex:
    push rbx
    mov rax, rdi
    test rax, rax
    jnz .hex_nonzero
    mov byte [rsi], '0'
    mov eax, 1
    pop rbx
    ret
.hex_nonzero:
    ; Write digits in reverse into temp area, then reverse
    xor ecx, ecx              ; digit count
    mov rbx, rsi              ; save buffer start
    lea rdi, [rsi + 16]       ; write from end of temp area backward
.hex_digit_loop:
    test rax, rax
    jz .hex_reverse
    mov rdx, rax
    and edx, 0xf
    cmp dl, 10
    jb .hex_dec_digit
    add dl, ('a' - 10)
    jmp .hex_store
.hex_dec_digit:
    add dl, '0'
.hex_store:
    dec rdi
    mov [rdi], dl
    shr rax, 4
    inc ecx
    jmp .hex_digit_loop
.hex_reverse:
    ; Copy from [rdi] to [rbx], ecx chars
    mov rax, rcx               ; return length
    xor edx, edx
.hex_copy_loop:
    cmp edx, ecx
    jge .hex_fmt_done
    movzx esi, byte [rdi + rdx]
    mov [rbx + rdx], sil
    inc edx
    jmp .hex_copy_loop
.hex_fmt_done:
    pop rbx
    ret

.sm_copy_str:
    ; rax = str payload (heap PyStrObject*)
    test rax, rax
    jz .sm_conv_failed         ; obj_str/obj_repr raised: nothing to copy
    mov [rbp-SM_ARMSTR], rax   ; save for DECREF
    mov rcx, [rax + PyStrObject.ob_size]
    lea rsi, [rax + PyStrObject.data]
    ; Ensure enough space for the entire string
    push rcx
    push rsi
    lea rdi, [r14 + rcx + 1]  ; need pos + len + 1 for null
    call .sm_ensure_cap
    pop rsi
    pop rcx
    ; Copy chars (memcpy-style)
    xor edx, edx
.sm_copy_loop:
    cmp rdx, rcx
    jge .sm_copy_done
    movzx eax, byte [rsi + rdx]
    mov [r13 + r14], al
    inc r14
    inc rdx
    jmp .sm_copy_loop
.sm_copy_done:
    mov rdi, [rbp-SM_ARMSTR]   ; DECREF temp str
    DECREF_REG rdi
    mov rcx, [rbp-SM_ARMPOS]   ; restore input pos
    jmp .sm_loop

.sm_get_arg:
    ; Get arg at index r15, increment r15
    ; Returns arg Value in rax (borrowed ref)
    cmp qword [rbp-SM_HASKEY], 1
    jne .sm_arg_positional
    mov rax, [rbp-SM_KEYVAL]
    mov qword [rbp-SM_HASKEY], 0
    ; CPython makes the keyed value the argument source and lets it be taken
    ; once: "%(a)*d" % {"a": 1} uses the 1 as the WIDTH and then has nothing
    ; left for the %d.  Without this the second fetch fell back to the mapping
    ; itself and complained about formatting a dict.  A mapping skips the
    ; arity check entirely, so counting here costs nothing else.
    inc r15
    ret
.sm_arg_positional:
    cmp qword [rbp-SM_ISTUPLE], 1
    je .sm_arg_tuple
    ; Single value, a mapping included -- "%s" % {"a": 1} formats the dict --
    ; and it is taken once: a second conversion has nothing left, which is
    ; what CPython reports as "not enough arguments" (its getnextarg runs
    ; with arglen = -1).  "%s %s" % 1 used to format the 1 twice.
    test r15, r15
    jnz .sm_arg_none
    mov rax, [rbp-SM_ARGS]
    inc r15
    ret
.sm_arg_tuple:
    mov rax, [rbp-SM_ARGS]     ; tuple
    mov rdx, r15
    cmp rdx, [rax + PyTupleObject.ob_size]
    jge .sm_arg_none
    mov rcx, [rax + PyTupleObject.ob_item]       ; Values
    mov rax, [rcx + rdx*8]                       ; arg Value
    inc r15
    ret
.sm_arg_none:
    ; Past the end of the argument list.  Substituting None here quietly
    ; formatted a missing argument as "None"; the format string is wrong and
    ; Python says so.
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "not enough arguments for format string"
    jmp .sm_error

;; .sm_ensure_cap — ensure buffer can hold rdi bytes total
;; rdi = required capacity. Preserves r14, r15, rbx, r12. Updates r13.
.sm_ensure_cap:
    cmp rdi, [rbp-SM_CAP]
    jbe .sm_cap_ok
    ; Double capacity until sufficient
    mov rax, [rbp-SM_CAP]
.sm_grow_loop:
    shl rax, 1
    cmp rdi, rax
    ja .sm_grow_loop
    ; rax = new capacity
    mov [rbp-SM_CAP], rax
    ; ALIGN, rather than assume.  This helper is reached from seven places at
    ; three different parities -- one push, two pushes, and none at all, some
    ; of them behind a jump that has already pushed -- so there is no single
    ; correction that is right for all of them, and no comment at any one
    ; site could stay true.  It passed its caller's parity straight through
    ; to ap_realloc, which reaches glibc realloc for any buffer past 512
    ; bytes; that was unreachable while the buffer started at 8 KB, and 256
    ; is what makes it live.  `and` costs one instruction and is right from
    ; anywhere.
    mov [rbp-SM_SAVERSP], rsp
    and rsp, -16
    cmp qword [rbp-SM_BUF], 0
    je .sm_spill_inline
    mov rdi, r13               ; old heap ptr
    mov rsi, rax               ; new size
    call ap_realloc
    jmp .sm_cap_grown
.sm_spill_inline:
    mov rdi, rax
    call ap_malloc
    push rax
    sub rsp, 8
    mov rdi, rax
    mov rsi, r13               ; inline stack buffer
    mov rdx, r14               ; bytes written so far
    call ap_memcpy
    add rsp, 8
    pop rax
.sm_cap_grown:
    mov rsp, [rbp-SM_SAVERSP]
    mov r13, rax
    mov [rbp-SM_BUF], rax
.sm_cap_ok:
    ret

.sm_done:
    ; Every argument must have been consumed.  A single non-tuple value counts
    ; as one; a mapping is addressed by key and has no count to check.
    cmp qword [rbp-SM_HASKEY], 1
    je .sm_arity_ok
    cmp qword [rbp-SM_ISMAP], 1
    je .sm_arity_ok
    cmp r15, [rbp-SM_NARGS]
    jb .sm_too_many
.sm_arity_ok:

    ; Null-terminate and create string.  Guarded rather than assumed: every
    ; append above ensures room for what IT writes, and the terminator is one
    ; byte more than any of them asked for.  While the buffer started at 8 KB
    ; and doubled, the slack made that unreachable; it is one byte past the
    ; end of a block that fits exactly.
    lea rdi, [r14 + 1]
    call .sm_ensure_cap
    mov byte [r13 + r14], 0

    ; Reuse exact str fmt or single str arg when output is byte-identical
    cmp qword [rbp-SM_ISBYTES], 0
    jne .sm_alloc_str
    mov rbx, [rbp-SM_FMT]
    IS_OBJ_TYPE rbx, str_type
    jne .sm_chk_arg_reuse
    cmp [rbx + PyStrObject.ob_size], r14
    jne .sm_chk_arg_reuse
    test r14, r14
    jz .sm_reuse_rbx
    mov rdi, r13
    lea rsi, [rbx + PyStrObject.data]
    mov rdx, r14
    extern ap_memcmp
    call ap_memcmp
    test eax, eax
    jz .sm_reuse_rbx
.sm_chk_arg_reuse:
    cmp qword [rbp-SM_ISTUPLE], 0
    jne .sm_alloc_str
    mov rbx, [rbp-SM_ARGS]
    V_TEST_PTR rbx, rax
    ja .sm_alloc_str
    IS_OBJ_TYPE rbx, str_type
    jne .sm_alloc_str
    cmp [rbx + PyStrObject.ob_size], r14
    jne .sm_alloc_str
    test r14, r14
    jz .sm_reuse_rbx
    mov rdi, r13
    lea rsi, [rbx + PyStrObject.data]
    mov rdx, r14
    call ap_memcmp
    test eax, eax
    jnz .sm_alloc_str
.sm_reuse_rbx:
    INCREF rbx
    jmp .sm_have_res
.sm_alloc_str:
    mov rdi, r13
    mov rsi, r14
    call str_new_heap
    mov rbx, rax               ; save result
.sm_have_res:

    mov rdi, [rbp-SM_BUF]      ; free heap buffer only if spilled from stack
    test rdi, rdi
    jz .sm_buf_freed
    call ap_free
.sm_buf_freed:

    mov rdi, [rbp-SM_KEYVAL]
    mov qword [rbp-SM_KEYVAL], 0
    XDECREF_V rdi, rcx

    mov rax, rbx               ; return result
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.sm_too_many:
    ; "bytes formatting" when that is what it is: bytes_mod goes through this
    ; function, and the message it produced named the wrong type.
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "not all arguments converted during string formatting"
    cmp qword [rbp-SM_ISBYTES], 0
    je .sm_error
    CSTRING rsi, "not all arguments converted during bytes formatting"
    jmp .sm_error

.sm_key_unterminated:
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "incomplete format key"
    jmp .sm_error
.sm_incomplete_format:
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "incomplete format"
    jmp .sm_error
.sm_need_mapping:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "format requires a mapping"
    jmp .sm_error

;; .sm_bad_conv(rsi = the byte index of the conversion character) -- CPython's
;; wording, which names the character twice and reports its index.  Reached
;; from both the spec path and the direct path on any unknown conversion.
.sm_bad_conv:
    ; Reached from .sm_spec_conv too, below its return address: the stack is
    ; reset as .sm_error resets it, so the two pushes leave the calls aligned.
    ; Fetch the next argument first so missing arguments report TypeError
    ; ("not enough arguments") before ValueError ("unsupported format character").
    lea rsp, [rbp - SM_FRAME - 40]
    push rsi
    push rsi
    call .sm_get_arg
    mov rdi, rbx
    mov rsi, [rsp]
    extern ucase_utf8_get
    call ucase_utf8_get
    ; Its index in characters: the bytes before it that start one.
    xor r8d, r8d
    xor esi, esi
.sm_bad_conv_count:
    cmp rsi, [rsp]
    jge .sm_bad_conv_counted
    movzx edx, byte [rbx + rsi]
    and edx, 0xc0
    inc rsi
    cmp edx, 0x80
    je .sm_bad_conv_count
    inc r8
    jmp .sm_bad_conv_count
.sm_bad_conv_counted:
    pop r9
    pop r9                      ; the byte index
    mov ecx, eax                ; a str shows '?' for what does not print
    mov edx, eax
    lea esi, [rax - 31]
    cmp esi, 126 - 31
    jbe .sm_bad_conv_raise
    cmp qword [rbp-SM_ISBYTES], 0
    jne .sm_bad_conv_bytes
    mov edx, '?'
    jmp .sm_bad_conv_raise
.sm_bad_conv_bytes:
    ; CPython has the byte as a signed char, and %c refuses a negative one --
    ; but not when it read the byte to see where a width or a precision ends.
    cmp eax, 0x80
    jb .sm_bad_conv_raise
    xor esi, esi                ; a digit that is not 0 makes it a width
    mov r10, r9
.sm_bad_conv_digit:
    dec r9
    movzx eax, byte [rbx + r9]  ; the '%' ends this at the latest
    sub eax, '0'
    cmp eax, 9
    ja .sm_bad_conv_digits
    or esi, eax
    jmp .sm_bad_conv_digit
.sm_bad_conv_digits:
    dec r10
    cmp r10, r9
    je .sm_bad_conv_signed      ; no digits at all
    cmp byte [rbx + r9], '.'
    je .sm_bad_conv_raise
    test esi, esi
    jnz .sm_bad_conv_raise
.sm_bad_conv_signed:
    lea rdi, [rel exc_OverflowError_type]
    CSTRING rsi, "character argument not in range(0x110000)"
    jmp .sm_error
.sm_bad_conv_raise:
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "unsupported format character '%c' (0x%x) at index %d"
    extern exc_format
    call exc_format
    jmp .sm_conv_failed

.sm_sc_refused:
    ; A bytes format says this of a float conversion whatever went wrong.
    cmp qword [rbp-SM_ISBYTES], 0
    je .sm_conv_failed
    movzx eax, byte [rbp-SM_CONV]
    or eax, 0x20
    sub eax, 'e'
    cmp eax, 'g' - 'e'
    ja .sm_conv_failed
    lea rsp, [rbp - SM_FRAME - 40]
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "float argument required, not %T"
    mov rdx, [rbp-SM_VALUE]
    call exc_format
    jmp .sm_conv_failed

.sm_key_raised:
    ; The mapping's own __getitem__ raised; the key is still ours.
    lea rsp, [rbp - SM_FRAME - 40]
    mov rdi, [rbp-SM_KEYOBJ]
    call obj_decref
    jmp .sm_conv_failed

.sm_key_error:
    ; CPython names the key that was missing, as an ordinary dict lookup does.
    ; A fixed message said only that one was.  The key is still ours here --
    ; the success path releases it, this one did not -- so it goes back once
    ; the exception has taken its own reference.
    lea rsp, [rbp - SM_FRAME - 40]      ; as .sm_error does, and for the same
    mov rdi, [rbp-SM_KEYOBJ]           ; reason
    extern set_key_error
    call set_key_error
    mov rdi, [rbp-SM_KEYOBJ]           ; the exception holds its own now
    call obj_decref
    mov rdi, [rbp-SM_BUF]
    test rdi, rdi
    jz .sm_ke_freed
    mov qword [rbp-SM_BUF], 0
    call ap_free
.sm_ke_freed:
    jmp .sm_error_ret           ; the caller reads the pending exception

;; A conversion's own call raised, and its exception is already pending.
;;
;; .sm_spec_conv is reached with a `call` and jumps here from below its
;; return address, so the stack is reset the way .sm_error resets it.  Unlike .sm_error there is
;; nothing to raise -- only the buffer to give back and the pending exception
;; to hand on.
;;
;; It hands it on by returning 0 with it pending, which a number slot's caller
;; tells from "this pair is not mine" by the pending exception.
.sm_conv_failed:
    lea rsp, [rbp - SM_FRAME - 40]      ; the five pushes, and nothing else
    mov rdi, [rbp-SM_BUF]
    test rdi, rdi
    jz .sm_cf_freed
    mov qword [rbp-SM_BUF], 0
    call ap_free
.sm_cf_freed:
    jmp .sm_error_ret           ; the caller reads the pending exception

;; The one way out.  rdi = the exception type, rsi = the message; the buffer
;; goes back, and the answer is (0, 0) with the exception pending.
.sm_error:
    ; Some of these sites are subroutines of this function, reached with a
    ; `call` -- so the return address is still on the stack, and popping the
    ; five saved registers over it put a return address in r15.  RAISE could
    ; ignore that, because it abandoned the whole stack; returning cannot.
    lea rsp, [rbp - SM_FRAME - 40]      ; the five pushes, and nothing else
    extern set_exception
    call set_exception
.sm_error_installed:
    mov rdi, [rbp-SM_BUF]
    test rdi, rdi
    jz .sm_error_ret
    mov qword [rbp-SM_BUF], 0
    call ap_free
.sm_error_ret:
    mov rdi, [rbp-SM_KEYVAL]
    mov qword [rbp-SM_KEYVAL], 0
    XDECREF_V rdi, rcx
    ; Release any in-flight spec object and converted argument owned by a
    ; directive that failed partway through.
    mov rdi, [rbp-SM_SPECOBJ]
    test rdi, rdi
    jz .sm_er_spec_done
    mov qword [rbp-SM_SPECOBJ], 0
    call obj_decref
.sm_er_spec_done:
    cmp qword [rbp-SM_OWNVAL], 0
    je .sm_er_val_done
    mov qword [rbp-SM_OWNVAL], 0
    mov rdi, [rbp-SM_VALUE]
    DECREF_V rdi, rsi
.sm_er_val_done:
    xor eax, eax
    xor edx, edx
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
;; Format one directive through format_apply_spec.  On entry SM_POS is the
;; index of the conversion character and SM_SPECST the start of the flags;
;; on exit SM_POS is just past it.  r13 (buffer), r14 (output position),
;; r15 (argument index), rbx and r12 belong to the caller's loop, so
;; everything here lives in frame slots.
.sm_spec_conv:
    mov r8, [rbp-SM_POS]
    movzx r9d, byte [rbx + r8]      ; the conversion character
    mov [rbp-SM_CONV], r9
    ; %i and %u are %d's spellings; format() knows only the one.  SM_CONV
    ; keeps the original, because the error messages name it.
    mov [rbp-SM_SPECCH], r9

    ; The conversions % understands.  Anything else was accepted and then
    ; formatted as though it had been %s, so `b"%z" % (1,)` answered b"1"
    ; where CPython raises and names the character.  %b is bytes' alone.
    push r8
    push r9
    lea rsi, [rel sm_convs]
    cmp qword [rbp-SM_ISBYTES], 0
    je .sm_sc_check
    lea rsi, [rel sm_convs_bytes]
.sm_sc_check:
    movzx ecx, r9b
.sm_sc_scan:
    movzx eax, byte [rsi]
    test al, al
    jz .sm_sc_bad
    cmp eax, ecx
    je .sm_sc_known
    inc rsi
    jmp .sm_sc_scan
.sm_sc_bad:
    mov rsi, [rsp + 8]          ; its index in the format
    add rsp, 16
    jmp .sm_bad_conv
.sm_sc_known:
    pop r9
    pop r8

    cmp r9b, 'i'
    je .sm_sc_as_d
    cmp r9b, 'u'
    je .sm_sc_as_d
    cmp r9b, 'r'
    je .sm_sc_as_s
    cmp r9b, 'a'
    je .sm_sc_as_s
    cmp r9b, 'c'
    je .sm_sc_as_s
    cmp qword [rbp-SM_ISBYTES], 0
    je .sm_sc_conv_kept
    cmp r9b, 'b'
    je .sm_sc_as_s              ; %b is bytes', and only exists there
    cmp r9b, 's'
    je .sm_sc_as_s
    jmp .sm_sc_conv_kept
.sm_sc_as_d:
    mov qword [rbp-SM_SPECCH], 'd'
    jmp .sm_sc_conv_kept
.sm_sc_as_s:
    ; %r, %a and %c each build a string first; what is left is a str spec.
    mov qword [rbp-SM_SPECCH], 's'
.sm_sc_conv_kept:
    inc r8
    mov [rbp-SM_POS], r8

    ; Collect printf flags (-, +, ' ', #, 0) in any order or combination,
    ; then emit a canonical format() spec: [align][sign][#][0][width][.prec][type].
    lea rdi, [rbp-SM_SPEC]
    xor r11d, r11d                      ; bit 0='-', 1='+', 2=' ', 3='#', 4='0'
    mov rax, [rbp-SM_SPECST]
    mov rdx, [rbp-SM_POS]
    dec rdx                             ; exclusive end of flags+width+prec
.sm_sc_scan_flags:
    cmp rax, rdx
    jge .sm_sc_flags_done
    movzx ecx, byte [rbx + rax]
    cmp cl, '-'
    je .sm_sc_f_minus
    cmp cl, '+'
    je .sm_sc_f_plus
    cmp cl, ' '
    je .sm_sc_f_space
    cmp cl, '#'
    je .sm_sc_f_alt
    cmp cl, '0'
    je .sm_sc_f_zero
    jmp .sm_sc_flags_done
.sm_sc_f_minus:
    or r11d, 1
    inc rax
    jmp .sm_sc_scan_flags
.sm_sc_f_plus:
    or r11d, 2
    inc rax
    jmp .sm_sc_scan_flags
.sm_sc_f_space:
    or r11d, 4
    inc rax
    jmp .sm_sc_scan_flags
.sm_sc_f_alt:
    or r11d, 8
    inc rax
    jmp .sm_sc_scan_flags
.sm_sc_f_zero:
    or r11d, 16
    inc rax
    jmp .sm_sc_scan_flags
.sm_sc_flags_done:
    ; A '*' width that came out negative means left-alignment, as a literal
    ; '-' flag does: CPython's "%*d" % (-6, 42) is '42    '.
    cmp qword [rbp-SM_STARWON], 0
    je .sm_sc_emit_flags
    cmp qword [rbp-SM_STARW], 0
    jge .sm_sc_emit_flags
    or r11d, 1

.sm_sc_emit_flags:
    ; String-like conversions (%s, %r, %a, %c, %b) ignore +, ' ', #, and 0.
    xor r10d, r10d
    mov rcx, [rbp-SM_SPECCH]
    cmp cl, 's'
    jne .sm_sc_emit_num
    mov byte [rdi], '>'
    test r11d, 1
    jz .sm_sc_emit_str_done
    mov byte [rdi], '<'
.sm_sc_emit_str_done:
    mov r10d, 1
    jmp .sm_sc_copy

.sm_sc_emit_num:
    ; Alignment: '-' overrides '0'; '0' alone pads between sign and digits ('=').
    test r11d, 1
    jnz .sm_sc_num_left
    test r11d, 16
    jnz .sm_sc_num_eq
    mov byte [rdi], '>'
    jmp .sm_sc_num_sign
.sm_sc_num_left:
    mov byte [rdi], '<'
    jmp .sm_sc_num_sign
.sm_sc_num_eq:
    mov byte [rdi], '='
.sm_sc_num_sign:
    mov r10d, 1
    ; '+' overrides ' ' in printf.
    test r11d, 2
    jnz .sm_sc_num_plus
    test r11d, 4
    jz .sm_sc_num_alt
    mov byte [rdi + r10], ' '
    inc r10
    jmp .sm_sc_num_alt
.sm_sc_num_plus:
    mov byte [rdi + r10], '+'
    inc r10
.sm_sc_num_alt:
    ; '#' is accepted and ignored by %d/%i/%u; forward it only to o/x/X/float.
    test r11d, 8
    jz .sm_sc_num_zero
    cmp cl, 'd'
    je .sm_sc_num_zero
    mov byte [rdi + r10], '#'
    inc r10
.sm_sc_num_zero:
    test r11d, 1
    jnz .sm_sc_copy
    test r11d, 16
    jz .sm_sc_copy
    mov byte [rdi + r10], '0'
    inc r10

    ; Copy width and precision from rax (past all flags), skipping h/l/L.
.sm_sc_copy:
    mov qword [rbp-SM_SAWDOT], 0
.sm_sc_copy_loop:
    mov rcx, [rbp-SM_POS]
    dec rcx
    cmp rax, rcx
    jge .sm_sc_copy_done
    movzx ecx, byte [rbx + rax]
    cmp cl, '.'
    je .sm_sc_copy_dot
    cmp cl, '*'
    je .sm_sc_copy_star
    cmp cl, 'h'
    je .sm_sc_copy_next
    cmp cl, 'l'
    je .sm_sc_copy_next
    cmp cl, 'L'
    je .sm_sc_copy_next
.sm_sc_copy_keep:
    cmp r10, 36                 ; the spec buffer is 40 bytes and grows up
    jge .sm_sc_copy_done
    mov [rdi + r10], cl
    inc r10
.sm_sc_copy_next:
    inc rax
    jmp .sm_sc_copy_loop

.sm_sc_copy_dot:
    cmp byte [rbp-SM_CONV], 'c'
    je .sm_sc_copy_done         ; a precision does not cut a character off
    mov qword [rbp-SM_SAWDOT], 1
    jmp .sm_sc_copy_keep

;; A '*' in the source stands for a number taken from the argument list; the
;; format-spec engine downstream knows nothing about '*', so the digits go in
;; here.  Which of the two it is follows from whether the '.' has gone by.
.sm_sc_copy_star:
    push rax
    mov rax, [rbp-SM_STARW]
    cmp qword [rbp-SM_SAWDOT], 0
    je .sm_sc_star_have
    mov rax, [rbp-SM_STARP]
.sm_sc_star_have:
    ; The sign is not part of the spec: a negative width has already become
    ; left-alignment, and a negative precision has already become zero.
    test rax, rax
    jns .sm_sc_star_emit
    neg rax
.sm_sc_star_emit:
    push rbx
    push r12
    xor r12d, r12d              ; digits pushed
.sm_sc_star_split:
    xor edx, edx
    mov ebx, 10
    div rbx                     ; rax = quotient, rdx = digit
    add rdx, '0'
    push rdx
    inc r12
    test rax, rax
    jnz .sm_sc_star_split
.sm_sc_star_pop:
    pop rcx
    cmp r10, 36                 ; the spec buffer is 40 bytes and grows up
    jge .sm_sc_star_skip
    mov [rdi + r10], cl
    inc r10
.sm_sc_star_skip:
    dec r12
    jnz .sm_sc_star_pop
    pop r12
    pop rbx
    pop rax
    jmp .sm_sc_copy_next

.sm_sc_copy_done:
    ; "%.f" asks for no digits, which a format spec has to spell out.
    cmp qword [rbp-SM_SAWDOT], 0
    je .sm_sc_precision_done
    cmp byte [rdi + r10 - 1], '.'
    jne .sm_sc_precision_done
    mov byte [rdi + r10], '0'
    inc r10
.sm_sc_precision_done:

    ; The conversion letter, mapped onto a spec type.
    mov rcx, [rbp-SM_CONV]
    cmp cl, 'i'
    jne .sm_sc_not_i
    mov cl, 'd'
.sm_sc_not_i:
    cmp cl, 'r'
    jne .sm_sc_store_type
    mov cl, 's'                     ; repr is applied to the value below
.sm_sc_store_type:
    mov rcx, [rbp-SM_SPECCH]
    mov [rdi + r10], cl
    inc r10

    lea rdi, [rbp-SM_SPEC]
    mov rsi, r10
    call str_new_heap
    mov [rbp-SM_SPECOBJ], rax

    call .sm_get_arg
    mov [rbp-SM_VALUE], rax
    mov qword [rbp-SM_OWNVAL], 0
    ; The three conversions a BYTES format spells differently come first: they
    ; take the argument as it is, and would not survive the numeric check.
    mov rcx, [rbp-SM_CONV]
    cmp qword [rbp-SM_ISBYTES], 0
    je .sm_sc_coerce
    cmp cl, 'b'
    je .sm_sc_bytes_like
    cmp cl, 's'
    je .sm_sc_bytes_like
    cmp cl, 'c'
    je .sm_sc_bytes_char
    ; CPython bytes/bytearray %i maps to %d before numeric coercion (gh-130928).
    cmp cl, 'i'
    jne .sm_sc_coerce
    mov qword [rbp-SM_CONV], 'd'

.sm_sc_coerce:
    ; The argument has to suit the conversion, and may need converting to it:
    ; %d takes a float and truncates, %f takes an int and widens, and both
    ; take anything offering __index__ or __float__.
    mov rdi, [rbp-SM_VALUE]
    mov rsi, [rbp-SM_CONV]
    extern fmt_percent_coerce
    call fmt_percent_coerce
    ERR_NULL .sm_sc_refused     ; or a raising __index__ or __float__
    mov [rbp-SM_VALUE], rax
    mov [rbp-SM_OWNVAL], rdx
    mov rcx, [rbp-SM_CONV]
    cmp cl, 'r'
    je .sm_sc_repr
    cmp cl, 'a'
    je .sm_sc_ascii
    cmp cl, 'c'
    je .sm_sc_char
    jmp .sm_sc_have_value_owned

.sm_sc_repr:
    cmp qword [rbp-SM_ISBYTES], 0
    jne .sm_sc_ascii
    mov rdi, [rbp-SM_VALUE]
    call obj_repr               ; err: 0 checked below
    ERR_NULL .sm_conv_failed
    mov [rbp-SM_VALUE], rax
    mov qword [rbp-SM_OWNVAL], 1
    jmp .sm_sc_format

.sm_sc_ascii:
    sub rsp, 16
    mov rax, [rbp-SM_VALUE]
    mov [rsp], rax
    mov rdi, rsp
    mov esi, 1
    extern builtin_ascii_fn
    call builtin_ascii_fn       ; err: .sm_conv_failed, two lines down
    add rsp, 16
    test rax, rax
    jz .sm_conv_failed
    mov [rbp-SM_VALUE], rax
    mov qword [rbp-SM_OWNVAL], 1
    jmp .sm_sc_format

.sm_sc_char:
    ; An integer becomes the character it numbers; a one-character string is
    ; already the answer.  Anything else, including a longer string, is not.
    mov rdi, [rbp-SM_VALUE]
    V_TEST_PTR rdi, rcx
    ja .sm_sc_char_int
    mov rcx, [rdi + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    je .sm_sc_char_str
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .sm_sc_char_int
.sm_sc_char_str:
    cmp qword [rdi + PyStrObject.ob_length], 1
    jne .sm_sc_char_bad
    INCREF rdi
    mov [rbp-SM_VALUE], rdi
    mov qword [rbp-SM_OWNVAL], 1
    jmp .sm_sc_format
.sm_sc_char_int:
    mov rdi, [rbp-SM_VALUE]
    extern obj_as_index
    call obj_as_index           ; err: checked below
    cmp qword [gs:ThreadState.current_exception], 0
    je .sm_sc_char_chk
    mov rdi, [gs:ThreadState.current_exception]
    lea rsi, [rel exc_TypeError_type]
    extern exc_isinstance
    call exc_isinstance         ; err: static exception type
    test eax, eax
    jnz .sm_sc_char_clr_bad
    mov rdi, [gs:ThreadState.current_exception]
    lea rsi, [rel exc_OverflowError_type]
    call exc_isinstance         ; err: static exception type
    test eax, eax
    jz .sm_conv_failed
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    jmp .sm_sc_char_range
.sm_sc_char_clr_bad:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    jmp .sm_sc_char_bad
.sm_sc_char_chk:
    test rax, rax
    js .sm_sc_char_range
    mov ecx, 0x110000
    cmp rax, rcx
    jge .sm_sc_char_range
    mov rdi, rax
    extern val_from_i64
    call val_from_i64
    sub rsp, 16
    mov [rsp], rax
    mov rdi, rsp
    mov esi, 1
    extern builtin_chr
    call builtin_chr            ; err: the range was checked above; it cannot refuse
    mov [rsp + 8], rax
    mov rdi, [rsp]
    DECREF_V rdi, rcx
    mov rax, [rsp + 8]
    add rsp, 16
    mov [rbp-SM_VALUE], rax
    mov qword [rbp-SM_OWNVAL], 1
    jmp .sm_sc_format
.sm_sc_char_range:
    lea rdi, [rel exc_OverflowError_type]
    CSTRING rsi, "%c arg not in range(0x110000)"
    jmp .sm_error
.sm_sc_char_bad:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "%c requires int or char"
    jmp .sm_error

;; %s and %b on a BYTES format: the argument must be bytes-like, and its bytes
;; go in unchanged.  Decoding it as latin-1 makes a str whose code points are
;; its bytes; bytes_mod re-encodes the result the same way, so the round trip
;; is exact.
.sm_sc_bytes_like:
    mov rdi, [rbp-SM_VALUE]
    extern bytes_mod_as_str
    call bytes_mod_as_str
    test rax, rax
    jz .sm_sc_bytes_bad
    mov [rbp-SM_VALUE], rax
    mov qword [rbp-SM_OWNVAL], 1
    jmp .sm_sc_format
.sm_sc_bytes_bad:
    lea rsp, [rbp - SM_FRAME - 40]      ; as .sm_error does
    cmp qword [gs:ThreadState.current_exception], 0
    jne .sm_error_installed
    mov rsi, [rbp-SM_VALUE]
    CSTRING rdi, `%b requires a bytes-like object, or an object that implements __bytes__, not '\x01'`
    extern set_type_error_with_name
    call set_type_error_with_name
    jmp .sm_error_installed

;; %c on a BYTES format: an integer in range(256), or a single byte
;; (bytes, bytearray, or a subclass of either).
.sm_sc_bytes_char:
    mov rdi, [rbp-SM_VALUE]
    V_TEST_PTR rdi, rcx
    ja .sm_sc_bc_int
    mov rcx, [rdi + PyObject.ob_type]
    extern bytes_type
    lea rdx, [rel bytes_type]
    cmp rcx, rdx
    je .sm_sc_bc_bytes
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jnz .sm_sc_bc_bytes
    extern bytearray_type
    lea rdx, [rel bytearray_type]
    cmp rcx, rdx
    je .sm_sc_bc_ba
    mov rdi, rcx
    mov rsi, rdx
    extern type_is_subtype
    call type_is_subtype
    test eax, eax
    jz .sm_sc_bc_int
.sm_sc_bc_ba:
    mov rdi, [rbp-SM_VALUE]
    cmp qword [rdi + PyByteArrayObject.ob_size], 1
    jne .sm_sc_bc_bad
    mov rax, [rdi + PyByteArrayObject.ob_bytes]
    movzx edi, byte [rax]
    jmp .sm_sc_bc_from_cp
.sm_sc_bc_bytes:
    cmp qword [rdi + PyBytesObject.ob_size], 1
    jne .sm_sc_bc_bad
    movzx edi, byte [rdi + PyBytesObject.data]
    jmp .sm_sc_bc_from_cp
.sm_sc_bc_int:
    mov rdi, [rbp-SM_VALUE]
    call obj_as_index           ; err: checked below
    cmp qword [gs:ThreadState.current_exception], 0
    je .sm_sc_bc_chk
    mov rdi, [gs:ThreadState.current_exception]
    lea rsi, [rel exc_TypeError_type]
    call exc_isinstance         ; err: static exception type
    test eax, eax
    jnz .sm_sc_bc_clr_bad
    mov rdi, [gs:ThreadState.current_exception]
    lea rsi, [rel exc_OverflowError_type]
    call exc_isinstance         ; err: static exception type
    test eax, eax
    jz .sm_conv_failed
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    jmp .sm_sc_bc_range
.sm_sc_bc_clr_bad:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    jmp .sm_sc_bc_bad
.sm_sc_bc_chk:
    test rax, rax
    jl .sm_sc_bc_range
    cmp rax, 255
    ja .sm_sc_bc_range
    mov rdi, rax
.sm_sc_bc_from_cp:
    ; One code point, which the re-encode turns back into the byte it names.
    ; It has to go in as UTF-8: a raw 0xff is not a str, and the re-encode
    ; read it as the lead byte of a sequence -- b"%c" % 255 came out b"\xc0".
    sub rsp, 32
    mov eax, edi
    mov rdi, rsp
    extern ucase_utf8_put
    call ucase_utf8_put         ; ecx = bytes written
    movsxd rsi, ecx
    mov rdi, rsp
    call str_new_heap
    add rsp, 32
    mov [rbp-SM_VALUE], rax
    mov qword [rbp-SM_OWNVAL], 1
    jmp .sm_sc_format
.sm_sc_bc_bad:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "%c requires an integer in range(256) or a single byte"
    jmp .sm_error
.sm_sc_bc_range:
    lea rdi, [rel exc_OverflowError_type]
    CSTRING rsi, "%c arg not in range(256)"
    jmp .sm_error

.sm_sc_have_value_owned:

.sm_sc_format:
    mov rdi, [rbp-SM_VALUE]
    mov rsi, [rbp-SM_SPECOBJ]
    ; printf mode: the two mini-languages agree except on what a precision
    ; means for an integer conversion, and this is the printf side.
    extern format_apply_spec_printf
    call format_apply_spec_printf   ; err: .sm_conv_failed, once the spec is released
    mov [rbp-SM_PIECE], rax

    mov rdi, [rbp-SM_SPECOBJ]
    mov qword [rbp-SM_SPECOBJ], 0
    call obj_decref
    cmp qword [rbp-SM_OWNVAL], 0
    je .sm_sc_no_own
    mov qword [rbp-SM_OWNVAL], 0
    ; DECREF_V and not obj_decref: what the argument check hands back may be
    ; an int or a float IMMEDIATE -- "%d" % 3.9 truncates to one -- and
    ; obj_decref would dereference it as a pointer.
    mov rdi, [rbp-SM_VALUE]
    DECREF_V rdi, rsi
.sm_sc_no_own:
    ; format_apply_spec runs __format__, which can raise.  The test is here
    ; rather than at the call so that the spec object and the owned value are
    ; released either way.
    cmp qword [rbp-SM_PIECE], 0
    je .sm_conv_failed

    ; Append the piece to the caller's buffer, advancing its position.
    mov rax, [rbp-SM_PIECE]
    mov r8, [rax + PyStrObject.ob_size]
    lea rdi, [r14 + r8 + 1]     ; + the NUL .sm_done writes after the last piece
    call .sm_ensure_cap
    mov rax, [rbp-SM_PIECE]
    mov r8, [rax + PyStrObject.ob_size]
    lea rsi, [rax + PyStrObject.data]
    xor ecx, ecx
.sm_sc_append:
    cmp rcx, r8
    jge .sm_sc_appended
    movzx eax, byte [rsi + rcx]
    mov [r13 + r14], al
    inc r14
    inc rcx
    jmp .sm_sc_append
.sm_sc_appended:
    mov rdi, [rbp-SM_PIECE]
    call obj_decref
    ret

END_FUNC str_mod_impl


;; ============================================================================
;; str_mod_subscript(rdi = the mapping, rsi = the key str) -> rax = Value, or 0
;; Fails: 0?
;;
;; `"%(a)s" % m` for any m with an mp_subscript, not only a dict -- the same
;; widening the operand classification got.  A dict keeps the direct lookup:
;; dict_get answers 0 for a miss where dict's own mp_subscript raises KeyError,
;; and str_mod's caller wants the former.
;;
;; The reference this hands back is borrowed for a dict and owned for anything
;; else, and str_mod treats it as borrowed throughout -- so a mapping of one's
;; own leaks one reference per key.  Releasing it here is not possible: the
;; value is read long after, and a raise anywhere between abandons the stack.
;; ============================================================================
DEF_FUNC_LOCAL str_mod_subscript
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    je .sms_dict
    REQUIRE_DICT_TYPE rax, rcx, .sms_generic
.sms_dict:
    call dict_get       ; err: returned as is; the caller tells a miss from a failure
    leave
    ret
.sms_generic:
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .sms_none
    mov rax, [rax + PyMappingMethods.mp_subscript]
    test rax, rax
    jz .sms_none
    call rax                    ; 0 with it pending when __getitem__ raised
    leave
    ret
.sms_none:
    xor eax, eax
    leave
    ret
END_FUNC str_mod_subscript
