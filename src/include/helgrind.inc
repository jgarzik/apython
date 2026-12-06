; helgrind.inc - Optional Valgrind Helgrind client-request annotations.
;
; Zero cost in normal builds (all macros expand to nothing unless -DHELGRIND
; is passed via `make HELGRIND=1`).  When enabled, emits the amd64 Valgrind
; magic sequence (`rol rdi, 3/13/61/51; xchg rbx, rbx`) so Helgrind tracks
; apython's custom 32-bit futex locks, STW barriers, and BRC release/acquire
; handoffs without false positives on the synchronization primitives themselves.

%ifndef HELGRIND_INC
%define HELGRIND_INC

%ifdef HELGRIND

HG_REQ_CLEAN_MEMORY      equ 0x48470000
HG_REQ_MUTEX_INIT_POST   equ 0x48470103
HG_REQ_MUTEX_DESTROY_PRE equ 0x48470104
HG_REQ_MUTEX_UNLOCK_PRE  equ 0x48470105
HG_REQ_MUTEX_UNLOCK_POST equ 0x48470106
HG_REQ_MUTEX_LOCK_PRE    equ 0x48470107
HG_REQ_MUTEX_LOCK_POST   equ 0x48470108
HG_REQ_HAPPENS_BEFORE    equ 0x48470121
HG_REQ_HAPPENS_AFTER     equ 0x48470122
HG_REQ_HAPPENS_FORGET    equ 0x48470123
HG_REQ_DISABLE_CHECKING  equ 0x48470127
HG_REQ_ENABLE_CHECKING   equ 0x48470128

; Invoke a 2-arg Helgrind client request.  Preserves EVERY GPR (clobbers flags).
; %1 = request code, %2 = register holding arg1 (must not be rsp), %3 = imm arg2.
%macro _HG_CREQ2 3
    push rax
    push rdx
    sub rsp, 48
    mov qword [rsp + 0], %1
    mov [rsp + 8], %2
    mov qword [rsp + 16], %3
    mov qword [rsp + 24], 0
    mov qword [rsp + 32], 0
    mov qword [rsp + 40], 0
    mov rax, rsp
    xor edx, edx
    rol rdi, 3
    rol rdi, 13
    rol rdi, 61
    rol rdi, 51
    xchg rbx, rbx
    add rsp, 48
    pop rdx
    pop rax
%endmacro

%macro HG_DISABLE_CHECKING 2        ; %1 = addr reg, %2 = byte length imm
    _HG_CREQ2 HG_REQ_DISABLE_CHECKING, %1, %2
%endmacro

%macro HG_DISABLE_CHECKING_REG 2    ; %1 = addr reg, %2 = byte length reg (neither rsp)
    push rax
    push rdx
    sub rsp, 48
    mov qword [rsp + 0], HG_REQ_DISABLE_CHECKING
    mov [rsp + 8], %1
    mov [rsp + 16], %2
    mov qword [rsp + 24], 0
    mov qword [rsp + 32], 0
    mov qword [rsp + 40], 0
    mov rax, rsp
    xor edx, edx
    rol rdi, 3
    rol rdi, 13
    rol rdi, 61
    rol rdi, 51
    xchg rbx, rbx
    add rsp, 48
    pop rdx
    pop rax
%endmacro

%macro HG_DISABLE_CHECKING_SYM 2    ; %1 = symbol, %2 = byte length imm
    push rdi
    lea rdi, [rel %1]
    _HG_CREQ2 HG_REQ_DISABLE_CHECKING, rdi, %2
    pop rdi
%endmacro

%macro HG_MUTEX_LOCK_PRE 1          ; %1 = mutex addr reg
    _HG_CREQ2 HG_REQ_DISABLE_CHECKING, %1, 4
    _HG_CREQ2 HG_REQ_MUTEX_LOCK_PRE, %1, 0
%endmacro

%macro HG_MUTEX_INIT_POST 1         ; %1 = mutex addr reg
    _HG_CREQ2 HG_REQ_DISABLE_CHECKING, %1, 4
    _HG_CREQ2 HG_REQ_MUTEX_INIT_POST, %1, 0
%endmacro

%macro HG_MUTEX_LOCK_POST 1         ; %1 = mutex addr reg
    _HG_CREQ2 HG_REQ_MUTEX_LOCK_POST, %1, 0
%endmacro

%macro HG_MUTEX_UNLOCK_PRE 1        ; %1 = mutex addr reg
    _HG_CREQ2 HG_REQ_MUTEX_UNLOCK_PRE, %1, 0
%endmacro

%macro HG_MUTEX_UNLOCK_POST 1       ; %1 = mutex addr reg
    _HG_CREQ2 HG_REQ_MUTEX_UNLOCK_POST, %1, 0
%endmacro

%macro HG_MUTEX_DESTROY_PRE 1       ; %1 = mutex addr reg
    _HG_CREQ2 HG_REQ_MUTEX_DESTROY_PRE, %1, 1
%endmacro

%macro HG_HAPPENS_BEFORE 1          ; %1 = sync-object addr reg
    _HG_CREQ2 HG_REQ_HAPPENS_BEFORE, %1, 0
%endmacro

%macro HG_HAPPENS_AFTER 1           ; %1 = sync-object addr reg
    _HG_CREQ2 HG_REQ_HAPPENS_AFTER, %1, 0
%endmacro

%macro HG_HAPPENS_BEFORE_SYM 1      ; %1 = sync-object symbol
    push rdi
    lea rdi, [rel %1]
    _HG_CREQ2 HG_REQ_HAPPENS_BEFORE, rdi, 0
    pop rdi
%endmacro

%macro HG_HAPPENS_AFTER_SYM 1       ; %1 = sync-object symbol
    push rdi
    lea rdi, [rel %1]
    _HG_CREQ2 HG_REQ_HAPPENS_AFTER, rdi, 0
    pop rdi
%endmacro

%macro HG_HAPPENS_FORGET 1          ; %1 = sync-object addr reg
    _HG_CREQ2 HG_REQ_HAPPENS_FORGET, %1, 0
%endmacro

%else ; !HELGRIND

%macro HG_DISABLE_CHECKING 2
%endmacro
%macro HG_DISABLE_CHECKING_REG 2
%endmacro
%macro HG_DISABLE_CHECKING_SYM 2
%endmacro
%macro HG_MUTEX_LOCK_PRE 1
%endmacro
%macro HG_MUTEX_INIT_POST 1
%endmacro
%macro HG_MUTEX_LOCK_POST 1
%endmacro
%macro HG_MUTEX_UNLOCK_PRE 1
%endmacro
%macro HG_MUTEX_UNLOCK_POST 1
%endmacro
%macro HG_MUTEX_DESTROY_PRE 1
%endmacro
%macro HG_HAPPENS_BEFORE 1
%endmacro
%macro HG_HAPPENS_AFTER 1
%endmacro
%macro HG_HAPPENS_BEFORE_SYM 1
%endmacro
%macro HG_HAPPENS_AFTER_SYM 1
%endmacro
%macro HG_HAPPENS_FORGET 1
%endmacro

%endif ; HELGRIND

%endif ; HELGRIND_INC
