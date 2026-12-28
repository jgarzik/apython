; decimal.inc - the native `_decimal`: objects, libmpdec's structures, helpers.
%ifndef DECIMAL_INC
%define DECIMAL_INC

; mpd_t
struc Mpd
    .flags:     resq 1          ; one byte; the rest is padding
    .exp:       resq 1
    .digits:    resq 1
    .len:       resq 1          ; words in use, 19 digits to each
    .alloc:     resq 1
    .data:      resq 1
endstruc
MPD_NEG          equ 0x01
MPD_INF          equ 0x02
MPD_NAN          equ 0x04
MPD_SNAN         equ 0x08
MPD_SPECIAL      equ MPD_INF | MPD_NAN | MPD_SNAN
MPD_STATIC       equ 0x10       ; the mpd_t itself is not libmpdec's to free
MPD_STATIC_DATA  equ 0x20       ; .data is the array inside the object
MPD_CONST_DATA   equ 0x80
MPD_DATAFLAGS    equ 0xE0

; mpd_context_t
struc MpdCtx
    .prec:      resq 1
    .emax:      resq 1
    .emin:      resq 1
    .traps:     resd 1
    .status:    resd 1
    .newtrap:   resd 1
    .round:     resd 1
    .clamp:     resd 1
    .allcr:     resd 1
endstruc

; mpd_spec_t
struc MpdSpec
    .min_width: resq 1
    .prec:      resq 1
    .type:      resb 1
    .align:     resb 1
    .sign:      resb 1
    .fill:      resb 5
    .dot:       resq 1
    .sep:       resq 1
    .grouping:  resq 1
endstruc

MPD_MAX_PREC     equ 999999999999999999
MPD_MIN_ETINY    equ -1999999999999999997
MPD_SSIZE_MAX    equ 0x7FFFFFFFFFFFFFFF
MPD_INT_MAX      equ 0x7FFFFFFF ; what mpd_qcmp answers for an unordered pair

; Conditions, as bits of a status word
DC_CLAMPED       equ 0x0001
DC_CONV_SYNTAX   equ 0x0002
DC_DIV_ZERO      equ 0x0004
DC_DIV_IMPOSS    equ 0x0008
DC_DIV_UNDEF     equ 0x0010
DC_INEXACT       equ 0x0040
DC_INV_CONTEXT   equ 0x0080
DC_INV_OP        equ 0x0100
DC_MALLOC        equ 0x0200
DC_FLOAT_OP      equ 0x0400
DC_OVERFLOW      equ 0x0800
DC_ROUNDED       equ 0x1000
DC_SUBNORMAL     equ 0x2000
DC_UNDERFLOW     equ 0x4000
DC_IEEE_INVALID  equ 0x03BA     ; every condition InvalidOperation stands for
DC_ERRORS        equ 0x03BE     ; those and DC_DIV_ZERO
DC_INVALID_SIGNALS equ 0x8000   ; not conditions: no flags, and an exception
DC_ERR_OCCURRED    equ 0x10000

RND_DOWN         equ 1
RND_CEILING      equ 2
RND_FLOOR        equ 3
RND_HALF_UP      equ 4
RND_HALF_EVEN    equ 6
RND_COUNT        equ 8

DEC_INLINE_WORDS equ 4

struc PyDecimal
    OB_HEAD
    .hash:      resq 1          ; -1 until asked for
    .mpd:       resb Mpd_size
    .words:     resq DEC_INLINE_WORDS
endstruc

struc PyDecContext
    OB_HEAD
    .ctx:       resb MpdCtx_size
    .capitals:  resq 1
    .traps:     resq 1          ; the SignalDicts over .ctx, or 0 until asked for
    .flags:     resq 1
endstruc

struc PySignalDict
    OB_HEAD
    .word:      resq 1          ; the flags it shows, or 0 once their context is gone
endstruc

struc PyDecManager
    OB_HEAD
    .local:     resq 1
    .global:    resq 1
endstruc

SIGNAL_COUNT     equ 9
CONDITION_COUNT  equ 5          ; InvalidOperation and the conditions below it

;; COPY_SETTINGS to, from -- copy an mpd_context_t.  Clobbers xmm0.
%macro COPY_SETTINGS 2
%assign %%off 0
%rep MpdCtx_size / 16
    movups xmm0, [%2 + %%off]
    movups [%1 + %%off], xmm0
%assign %%off %%off + 16
%endrep
%endmacro

;; DEC_CHECK value, label -- take label unless the Value, in a callee-saved
;; register, is a Decimal or an instance of a subclass.
%macro DEC_CHECK 2
    V_TEST_PTR %1, rax
    ja %2
    IS_OBJ_TYPE %1, decimal_type
    je %%yes
    mov rdi, %1
    call dec_is_subtype
    test eax, eax
    jz %2
%%yes:
%endmacro

;; DEC_GETSET name, getter, setter -- GEN_GETSET for functions of the same file.
%macro DEC_GETSET 2-3 0          ; %1 = name, %2 = getter, %3 = setter; dict in rbx
    mov rdi, rbx
    lea rsi, [rel %1]
    lea rdx, [rel %2]
%ifidn %3, 0
    xor ecx, ecx
%else
    lea rcx, [rel %3]
%endif
    call dict_add_getset
%endmacro

;; DEC_GETSET_HIDDEN name, getter, setter -- DEC_GETSET whose class access
;; raises AttributeError (decimal.Context.flags/.traps).
%macro DEC_GETSET_HIDDEN 3
    DEC_GETSET %1, %2, %3
    lea rdi, [rel %1]
    call str_intern_cstr
    mov rsi, rax
    mov rdi, rbx
    extern dict_get
    call dict_get
    or qword [rax + PyGetSetDescrObject.gs_flags], GS_HIDE_ON_CLASS
%endmacro

%endif ; DECIMAL_INC
