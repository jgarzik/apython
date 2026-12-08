; Strings in section .rodata and waived mutable buffers in .data are allowed.
section .rodata
msg: db "hello", 0

section .data
buf: db " ", 0 ; lint: mutable (writable buffer)
