; audit.inc - Typed sys.audit emission descriptor constants for audit_emit_typed.
;
; audit_emit_typed(rdi=event_cstr, rsi=desc, rdx=a0, rcx=a1, r8=a2, r9=a3) -> 0/-1
;   desc = (nargs << 8) | t0 | (t1 << 2) | (t2 << 4) | (t3 << 6)
;   where each 2-bit type code is:
;     AUDIT_T_OBJ   (0) - borrowed Python Value
;     AUDIT_T_INT   (1) - int64 boxed via val_from_i64
;     AUDIT_T_BYTES (2) - NUL-terminated C string boxed as Python bytes
;     AUDIT_T_DIRFD (3) - int64 dir_fd (AT_FDCWD=-100 mapped to -1), boxed as int

%ifndef AUDIT_INC
%define AUDIT_INC

AUDIT_T_OBJ   equ 0
AUDIT_T_INT   equ 1
AUDIT_T_BYTES equ 2
AUDIT_T_DIRFD equ 3

%define AUDIT_D1(a)          ((1 << 8) | (a))
%define AUDIT_D2(a, b)       ((2 << 8) | (a) | ((b) << 2))
%define AUDIT_D3(a, b, c)    ((3 << 8) | (a) | ((b) << 2) | ((c) << 4))
%define AUDIT_D4(a, b, c, d) ((4 << 8) | (a) | ((b) << 2) | ((c) << 4) | ((d) << 6))

%endif ; AUDIT_INC
