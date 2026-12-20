;; The functions of a Unicode database that read one property off a run table.
;; unicodedata.asm makes the current database's and ucd32.asm those of 3.2.

%ifndef UCD_INC
%define UCD_INC

;; UCD_STR_PROP function, "python name", table -- the pooled string a code
;; point's row names
%macro UCD_STR_PROP 3
DEF_FUNC %1
    CSTRING rdx, %2
    mov ecx, 1
    call ud_char_arg
    ERR_M1 .fail
    mov edx, eax
    lea rdi, [rel %3_starts]
    mov rsi, [rel %3_count]
    call udp_run_lookup
    lea rcx, [rel %3_strings]
    mov rdi, [rcx + rax * 8]
    call str_from_cstr_heap
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC %1
%endmacro

;; UCD_INT_PROP function, "python name", table -- the number itself
%macro UCD_INT_PROP 3
DEF_FUNC %1
    CSTRING rdx, %2
    mov ecx, 1
    call ud_char_arg
    ERR_M1 .fail
    mov edx, eax
    lea rdi, [rel %3_starts]
    mov rsi, [rel %3_count]
    call udp_run_lookup
    movsxd rdi, eax
    call val_from_i64
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC %1
%endmacro

%endif ; UCD_INC
