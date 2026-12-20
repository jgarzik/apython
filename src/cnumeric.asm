; cnumeric.asm - the C library's float conversions, in the "C" locale.
;
; strtod and printf's %e, %f and %g read and write the decimal point that
; setlocale() chose, and Python's float(), repr(), format() and literals use
; a '.' whatever that is.

%include "macros.inc"
%include "object.inc"

LC_ALL_MASK equ 0x1fbf

extern newlocale
extern snprintf
extern strtod_l
extern uselocale

section .text

;; cnum_locale() -> rax = the "C" locale_t
;;
;; glibc answers the same static object each time, so two threads that both
;; find the word empty store one value.
DEF_FUNC_LOCAL cnum_locale
    mov rax, [rel cnum_c_locale]
    test rax, rax
    jnz .have
    mov edi, LC_ALL_MASK
    CSTRING rsi, "C"
    xor edx, edx
    call newlocale wrt ..plt
    mov [rel cnum_c_locale], rax
.have:
    leave
    ret
END_FUNC cnum_locale

;; strtod_c(rdi = a C string, rsi = where to store its end, or 0) -> xmm0
SDC_S     equ 8
SDC_END   equ 16
SDC_FRAME equ 16                ; 0 pushes, 16-aligned
DEF_FUNC strtod_c, SDC_FRAME
    mov [rbp - SDC_S], rdi
    mov [rbp - SDC_END], rsi
    call cnum_locale
    mov rdx, rax
    mov rdi, [rbp - SDC_S]
    mov rsi, [rbp - SDC_END]
    call strtod_l wrt ..plt
    leave
    ret
END_FUNC strtod_c

;; snprintf_c(rdi = a buffer, esi = its size, rdx = a format with one double
;;   and a '*' precision, ecx = that precision, xmm0 = the double)
;;   -> eax = the length of the whole text
SPC_BUF   equ 8
SPC_SIZE  equ 16
SPC_FMT   equ 24
SPC_PREC  equ 32
SPC_VALUE equ 40
SPC_OLD   equ 48
SPC_FRAME equ 48                ; 0 pushes, 16-aligned
DEF_FUNC snprintf_c, SPC_FRAME
    mov [rbp - SPC_BUF], rdi
    mov [rbp - SPC_SIZE], rsi
    mov [rbp - SPC_FMT], rdx
    mov [rbp - SPC_PREC], rcx
    movsd [rbp - SPC_VALUE], xmm0
    call cnum_locale
    mov rdi, rax
    call uselocale wrt ..plt    ; this thread's alone
    mov [rbp - SPC_OLD], rax
    mov rdi, [rbp - SPC_BUF]
    mov rsi, [rbp - SPC_SIZE]
    mov rdx, [rbp - SPC_FMT]
    mov rcx, [rbp - SPC_PREC]
    movsd xmm0, [rbp - SPC_VALUE]
    mov eax, 1                  ; one xmm register holds an argument
    call snprintf wrt ..plt
    mov [rbp - SPC_SIZE], rax
    mov rdi, [rbp - SPC_OLD]
    call uselocale wrt ..plt
    mov rax, [rbp - SPC_SIZE]
    leave
    ret
END_FUNC snprintf_c

section .bss
alignb 8
cnum_c_locale: resq 1
