; builtindoc.inc - a row of the table src/compiler/gen_builtins_doc.py makes.
%ifndef BUILTINDOC_INC
%define BUILTINDOC_INC

struc BuiltinDoc
    .owner:     resq 1          ; a type's name, a module's, or "" for builtins
    .name:      resq 1
    .sig:       resq 1          ; __text_signature__, or 0
    .doc:       resq 1          ; __doc__, or 0
    .arity:     resq 1          ; a BAR_* style, the limit << 8, and one more
                                ; than the fewest it takes << 32; or 0
    .required:  resq 1          ; "a,b": what it must be given, when it says
                                ; which one is missing; or 0
    .params:    resq 1          ; a ClinicSpec (clinic.inc), when CPython words
                                ; what is wrong with its keywords by that; or 0
endstruc

;; How CPython words a wrong argument count.
BAR_NONE        equ 1           ; "takes no arguments (N given)"
BAR_ONE         equ 2           ; "takes exactly one argument (N given)"
BAR_EXPECTED    equ 3           ; "expected at most M arguments, got N"
BAR_AT_MOST     equ 4           ; "takes at most M arguments (N given)"
BAR_EXPECTED_N  equ 5           ; "expected M arguments, got N"
BAR_EXACTLY     equ 6           ; "takes exactly M arguments (N given)"
BAR_STYLE       equ 0x1f
BAR_UNNAMED     equ 0x20        ; the last of those and "takes at most" call it
                                ; "function", whatever it is
BAR_NO_KEYWORDS equ 0x40        ; it refuses keywords
BAR_BARE        equ 0x80        ; and goes by its name alone when it does, unless
                                ; it is a method that was not bound
BAR_LIMIT_SHIFT equ 8
BAR_MIN_SHIFT   equ 32
; In the byte above the fewest:
BAR_AT_LEAST_POS equ 1          ; "takes at least M positional arguments (N given)"
BAR_EXACTLY_POS equ 2           ; "takes exactly M positional arguments (N given)"
BAR_DEFINING_BIT equ 48         ; it is told which class defines it, so that binding
                                ; it makes a builtin_method (METH_METHOD)

%endif ; BUILTINDOC_INC
