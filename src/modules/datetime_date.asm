; datetime_date.asm - datetime.date, and the named tuple isocalendar() gives.

%include "macros.inc"
%include "object.inc"
%include "methodinit.inc"
%include "clinic.inc"
%include "datetime.inc"

extern add_new_staticmethod
extern builtin_func_new_checked
extern bytes_hash_raw
extern classmethod_descriptor_type
extern clinic_bind
extern core_publish
extern core_publish_str
extern datetime_type
extern delta_make
extern dict_add_getset
extern dict_new
extern dict_set_str
extern dt_bad_arg
extern dt_bind
extern dt_broken_down
extern dt_call_method
extern dt_check_tz
extern dt_clear
extern dt_compared
extern dt_count_args
extern dt_dealloc
extern dt_from_state
extern dt_int
extern dt_ints
extern dt_iso_to_ymd
extern dt_iso_week1
extern dt_load
extern dt_make
extern dt_make_like
extern dt_memcmp
extern dt_need_str
extern dt_ord_to_ymd
extern dt_parse_date
extern dt_pickled
extern dt_put2
extern dt_put_cstr
extern dt_put_date
extern dt_put_digits
extern dt_put_hms
extern dt_state
extern dt_strftime
extern dt_struct_time
extern dt_time_call
extern dt_timestamp
extern dt_traverse
extern dt_type_is
extern dt_weekday
extern dt_ymd_to_ord
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_format
extern gc_alloc
extern gc_track
extern instance_setattr
extern mn___add__
extern mn___format__
extern mn___radd__
extern mn___reduce__
extern mn___rsub__
extern mn___sub__
extern new_check_class
extern obj_decref
extern obj_str
extern str_intern_cstr
extern str_new
extern str_type
extern str_vformat
extern timedelta_type
extern tuple_dealloc
extern tuple_new
extern tuple_traverse
extern tuple_type
extern type_stamp_methods
extern type_type

section .text

;; date_construct(rdi = type, rsi = arguments, rdx = how many) -> rax = a date
;; Fails: 0
DCN_TYPE  equ 8
DCN_STATE equ 24                ; ten bytes of it
DCN_SLOTS equ 48
DCN_F     equ 120
DCN_FRAME equ 120               ; + 1 push = 128, 16-aligned
DEF_FUNC_LOCAL date_construct, DCN_FRAME
    push rbx
    mov rbx, rsi
    mov [rbp - DCN_TYPE], rdi
    mov [rbp - DCN_SLOTS], rdx
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .counted
    sub rdx, [rax + PyTupleObject.ob_size]
.counted:
    cmp rdx, 1
    jne .numbers
    mov rdi, [rbx]
    mov esi, DT_DATE
    lea rdx, [rbp - DCN_STATE]
    call dt_pickled             ; err: rax is negative then
    test rax, rax
    jz .numbers
    mov qword [gs:ThreadState.kw_names_pending], 0
    js .fail
    mov rdi, [rbp - DCN_TYPE]
    lea rsi, [rbp - DCN_STATE]
    xor edx, edx
    mov ecx, DT_DATE
    call dt_from_state          ; err: 0 is the answer then
    jmp .out
.numbers:
    mov rdi, rbx
    mov rsi, [rbp - DCN_SLOTS]
    lea rdx, [rel date_spec]
    lea rcx, [rbp - DCN_SLOTS]
    mov r8d, 3
    call dt_bind
    ERR_M1 .fail
    lea rdi, [rbp - DCN_SLOTS]
    lea rsi, [rbp - DCN_F]
    mov edx, 3
    call dt_ints
    ERR_M1 .fail
    mov rdi, [rbp - DCN_TYPE]
    lea rsi, [rbp - DCN_F]
    mov edx, DT_DATE
    call dt_make                ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC date_construct

;; date_new(rdi = args, rsi = how many) -> rax = date.__new__()'s answer
;; Fails: 0
DEF_FUNC_LOCAL date_new
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel date_type]
    call new_check_class
    ERR_NULL .out
    mov rdi, rax
    lea rsi, [rbx + ARG1]
    lea rdx, [r12 - 1]
    call date_construct         ; err: 0 is the answer then
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC date_new

;; ############################################################################
;;                       OTHER WAYS TO MAKE ONE
;; ############################################################################

;; date_fromtimestamp(rdi = args) -> rax = the local date of a timestamp
;; Fails: 0
DFT_CLS   equ 8
DFT_F     equ 80
DFT_FRAME equ 80                ; + 0 pushes = 80, 16-aligned
DEF_FUNC_LOCAL date_fromtimestamp, DFT_FRAME
    mov rax, [rdi]
    mov [rbp - DFT_CLS], rax
    mov rdi, [rdi + ARG1]
    mov esi, 1
    call dt_timestamp           ; err: rdx is negative then
    test rdx, rdx
    js .fail
    mov rdi, rax
    mov esi, 1
    lea rdx, [rbp - DFT_F]
    call dt_broken_down
    ERR_M1 .fail
    lea rdi, [rbp - DFT_CLS]
    lea rsi, [rbp - DFT_F]
    call date_as_class          ; err: 0 is the answer then
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC date_fromtimestamp

;; date_as_class(rdi = the arguments a class method got, rsi = a DtF with a
;;               date) -> rax = an instance of the class; a datetime's clock is
;;   at midnight
;; Fails: 0
DEF_FUNC_LOCAL date_as_class
    mov rdi, [rdi]
    xor eax, eax
    mov [rsi + DtF.hour], rax
    mov [rsi + DtF.minute], rax
    mov [rsi + DtF.second], rax
    mov [rsi + DtF.us], rax
    mov [rsi + DtF.tz], rax
    mov [rsi + DtF.fold], rax
    mov edx, DT_DATE
    call dt_make_like           ; err: 0 is the answer then
    leave
    ret
END_FUNC date_as_class

;; date_today(rdi = args) -> rax = cls.fromtimestamp(time.time())
;; Fails: 0
DTD_NOW   equ 8
DTD_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL date_today, DTD_FRAME
    push rbx
    mov rbx, [rdi]
    mov esi, DTN_time
    xor edx, edx
    xor ecx, ecx
    call dt_time_call
    ERR_NULL .out
    mov [rbp - DTD_NOW], rax
    mov rdi, rbx
    mov esi, DTN_fromtimestamp
    lea rdx, [rbp - DTD_NOW]
    mov ecx, 1
    call dt_call_method         ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, [rbp - DTD_NOW]
    DECREF_V rdi, rcx
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
END_FUNC date_today

;; date_fromordinal(rdi = args, rsi = how many) -> rax = the date with that
;;   ordinal
;; Fails: 0
DFO_F     equ 72
DFO_FRAME equ 72                ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL date_fromordinal, DFO_FRAME
    push rbx
    mov rbx, rdi
    CSTRING rdi, "fromordinal"
    dec rsi
    mov edx, 1
    call dt_count_args
    ERR_M1 .fail
    mov rdi, [rbx + ARG1]
    call dt_int                 ; err: rdx is negative then
    test rdx, rdx
    js .fail
    test eax, eax
    jle .too_small
    mov edi, eax
    call dt_ord_to_ymd
    mov [rbp - DFO_F + DtF.year], rax
    mov [rbp - DFO_F + DtF.month], rcx
    mov [rbp - DFO_F + DtF.day], rdx
    mov rdi, rbx
    lea rsi, [rbp - DFO_F]
    call date_as_class          ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.too_small:
    SET_EXC exc_ValueError_type, "ordinal must be >= 1"
.fail:
    RET_NULL
    jmp .out
END_FUNC date_fromordinal

;; date_fromisoformat(rdi = args) -> rax = the date a string spells
;; Fails: 0
DFI_F     equ 72
DFI_FRAME equ 72                ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL date_fromisoformat, DFI_FRAME
    push rbx
    mov rbx, rdi
    mov rdi, [rdi + ARG1]
    lea rsi, [rel str_type]
    call dt_type_is
    test eax, eax
    jz .not_str
    mov rdi, [rbx + ARG1]
    mov rsi, [rdi + PyStrObject.ob_size]
    cmp rsi, 10
    ja .invalid
    mov eax, 1 << 7 | 1 << 8 | 1 << 10
    bt eax, esi
    jnc .invalid
    lea rdi, [rdi + PyStrObject.data]
    lea rdx, [rbp - DFI_F]
    call dt_parse_date
    test eax, eax
    js .invalid
    mov rdi, rbx
    lea rsi, [rbp - DFI_F]
    call date_as_class          ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.not_str:
    SET_EXC exc_TypeError_type, "fromisoformat: argument must be str"
    RET_NULL
    jmp .out
.invalid:
    mov rdi, [rbx + ARG1]
    pop rbx
    leave
    jmp dt_bad_iso
END_FUNC date_fromisoformat

;; dt_bad_iso(rdi = Value) -> rax = 0, with ValueError
DEF_FUNC dt_bad_iso
    mov rdx, rdi
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "Invalid isoformat string: %R"
    call exc_format
    RET_NULL
    leave
    ret
END_FUNC dt_bad_iso

;; date_fromisocalendar(rdi = args, rsi = how many) -> rax = the date of an ISO
;;   year, week and weekday
;; Fails: 0
DIC_SLOTS equ 24
DIC_F     equ 96
DIC_FRAME equ 104               ; + 1 push = 112, 16-aligned
DEF_FUNC_LOCAL date_fromisocalendar, DIC_FRAME
    push rbx
    mov rbx, rdi
    add rdi, 8
    dec rsi
    lea rdx, [rel date_iso_spec]
    lea rcx, [rbp - DIC_SLOTS]
    call clinic_bind
    ERR_M1 .fail
    lea rdi, [rbp - DIC_SLOTS]
    lea rsi, [rbp - DIC_F]
    mov edx, 3
    call dt_ints
    ERR_M1 .maybe_range
    lea rdi, [rbp - DIC_F]
    call dt_iso_to_ymd
    test eax, eax
    js .bad
    mov rdi, rbx
    lea rsi, [rbp - DIC_F]
    call date_as_class          ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.maybe_range:
    mov rax, [gs:ThreadState.current_exception]
    mov rax, [rax + PyObject.ob_type]
    CMP_SYM rax, exc_OverflowError_type
    jne .fail
    SET_EXC exc_ValueError_type, "ISO calendar component out of range"
.fail:
    RET_NULL
    jmp .out
.bad:
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "Year is out of range: %d"
    mov rdx, [rbp - DIC_F + DtF.year]
    cmp eax, -4
    je .refuse
    CSTRING rsi, "Invalid week: %d"
    mov rdx, [rbp - DIC_F + DtF.month]
    cmp eax, -2
    je .refuse
    CSTRING rsi, "Invalid day: %d (range is [1, 7])"
    mov rdx, [rbp - DIC_F + DtF.day]
.refuse:
    call exc_format
    jmp .fail
END_FUNC date_fromisocalendar

;; ############################################################################
;;                       ARITHMETIC
;; ############################################################################

;; date_shift(rdi = a date, rsi = a timedelta, edx = 1 or -1) -> rax = the date
;;   that many days on, in the same class
;; Fails: 0
DSH_TYPE  equ 8
DSH_F     equ 88
DSH_FRAME equ 88                ; + 1 push = 96, 16-aligned
DEF_FUNC_LOCAL date_shift, DSH_FRAME
    push rbx
    mov rax, [rdi + PyObject.ob_type]
    mov [rbp - DSH_TYPE], rax
    movsxd rbx, edx
    imul rbx, [rsi + PyDelta.days]
    movzx eax, word [rdi + PyDt.year]
    xchg al, ah
    movzx esi, byte [rdi + PyDt.month]
    movzx edx, byte [rdi + PyDt.day]
    mov edi, eax
    call dt_ymd_to_ord
    lea rdi, [rax + rbx]
    lea rax, [rdi - 1]
    cmp rax, DT_MAXORDINAL
    jae .range
    call dt_ord_to_ymd
    mov [rbp - DSH_F + DtF.year], rax
    mov [rbp - DSH_F + DtF.month], rcx
    mov [rbp - DSH_F + DtF.day], rdx
    lea rdi, [rbp - DSH_TYPE]
    lea rsi, [rbp - DSH_F]
    call date_as_class          ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.range:
    SET_EXC exc_OverflowError_type, "date value out of range"
    RET_NULL
    jmp .out
END_FUNC date_shift

;; date_plain(rdi = Value) -> eax = 1 for a date that is no datetime
DEF_FUNC_LOCAL date_plain, 8            ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    lea rsi, [rel date_type]
    call dt_type_is
    test eax, eax
    jz .out
    mov rdi, rbx
    lea rsi, [rel datetime_type]
    call dt_type_is
    xor eax, 1
.out:
    pop rbx
    leave
    ret
END_FUNC date_plain

;; date_add(rdi, rsi = Values) -> rax = the date a timedelta later
;; Fails: 0?
DEF_FUNC_LOCAL date_add
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    call date_plain
    test eax, eax
    jnz .ordered
    xchg rbx, r12
    mov rdi, rbx
    call date_plain
    test eax, eax
    jz .out
.ordered:
    mov rdi, r12
    lea rsi, [rel timedelta_type]
    call dt_type_is
    test eax, eax
    jz .out
    mov rdi, rbx
    mov rsi, r12
    mov edx, 1
    call date_shift             ; err: 0 is the answer then
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC date_add

;; date_subtract(rdi, rsi = Values) -> rax = a date less a timedelta, or the
;;   timedelta between two dates
;; Fails: 0?
DSB_FRAME equ 8                 ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL date_subtract, DSB_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    call date_plain
    test eax, eax
    jz .out
    mov rdi, r12
    call date_plain
    test eax, eax
    jnz .dates
    mov rdi, r12
    lea rsi, [rel timedelta_type]
    call dt_type_is
    test eax, eax
    jz .out
    mov rdi, rbx
    mov rsi, r12
    mov edx, -1
    call date_shift             ; err: 0 is the answer then
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.dates:
    mov rdi, rbx
    call date_ordinal
    mov r13d, eax
    mov rdi, r12
    call date_ordinal
    sub r13, rax
    lea rdi, [rel timedelta_type]
    mov rsi, r13
    xor edx, edx
    xor ecx, ecx
    call delta_make             ; err: no two dates are too far apart
    jmp .out
END_FUNC date_subtract

;; date_ordinal(rdi = a date or datetime) -> rax = its ordinal
DEF_FUNC_BARE_LOCAL date_ordinal
    movzx eax, word [rdi + PyDt.year]
    xchg al, ah
    movzx esi, byte [rdi + PyDt.month]
    movzx edx, byte [rdi + PyDt.day]
    mov edi, eax
    jmp dt_ymd_to_ord
END_FUNC date_ordinal

;; date_richcompare(rdi = a date, rsi = Value, edx = PY_*) -> rax = bool
;; Fails: 0?
DEF_FUNC_LOCAL date_richcompare, 8      ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    mov rdi, rsi
    lea rsi, [rel date_type]
    call dt_type_is
    test eax, eax
    jz .out
    lea rdi, [rbx + PyDt.year]
    lea rsi, [r12 + PyDt.year]
    mov edx, DT_DATE_BYTES
    call dt_memcmp
    mov esi, r13d
    call dt_compared
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC date_richcompare

;; date_hash(rdi = a date) -> rax = its hash
DEF_FUNC_LOCAL date_hash, 8             ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rax, [rbx + PyDt.hash]
    test rax, rax
    jnz .out
    lea rdi, [rbx + PyDt.year]
    mov esi, DT_DATE_BYTES
    call bytes_hash_raw
    mov [rbx + PyDt.hash], rax
.out:
    pop rbx
    leave
    ret
END_FUNC date_hash

;; ############################################################################
;;                       TEXT
;; ############################################################################

;; date_repr(rdi = a date) -> rax = str
;; Fails: 0
DPR_ARGS  equ 32
DPR_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL date_repr, DPR_FRAME
    mov rax, [rdi + PyObject.ob_type]
    mov [rbp - DPR_ARGS], rax
    movzx eax, word [rdi + PyDt.year]
    xchg al, ah
    mov [rbp - DPR_ARGS + 8], rax
    movzx eax, byte [rdi + PyDt.month]
    mov [rbp - DPR_ARGS + 16], rax
    movzx eax, byte [rdi + PyDt.day]
    mov [rbp - DPR_ARGS + 24], rax
    CSTRING rdi, "%N(%d, %d, %d)"
    lea rsi, [rbp - DPR_ARGS]
    call str_vformat            ; err: 0 is the answer then
    leave
    ret
END_FUNC date_repr

;; date_str(rdi = a date) -> rax = self.isoformat()
;; Fails: 0
DEF_FUNC date_str
    mov esi, DTN_isoformat
    xor edx, edx
    xor ecx, ecx
    call dt_call_method         ; err: 0 is the answer then
    leave
    ret
END_FUNC date_str

;; date_isoformat(rdi = args) -> rax = "YYYY-MM-DD"
DIF_F     equ 72
DIF_BUF   equ 96
DIF_FRAME equ 96                ; + 0 pushes = 96, 16-aligned
DEF_FUNC_LOCAL date_isoformat, DIF_FRAME
    mov rdi, [rdi]
    lea rsi, [rbp - DIF_F]
    call dt_load
    lea rdi, [rbp - DIF_BUF]
    lea rsi, [rbp - DIF_F]
    call dt_put_date
    lea rdi, [rbp - DIF_BUF]
    mov esi, 10
    call str_new
    leave
    ret
END_FUNC date_isoformat

;; date_ctime(rdi = args) -> rax = "Thu Jan  2 03:04:05 2020", for a datetime
;;   too
DCT_F     equ 72
DCT_BUF   equ 104
DCT_FRAME equ 112               ; + 0 pushes = 112, 16-aligned
DEF_FUNC date_ctime, DCT_FRAME
    mov rdi, [rdi]
    lea rsi, [rbp - DCT_F]
    call dt_load
    mov edi, [rbp - DCT_F + DtF.year]
    mov esi, [rbp - DCT_F + DtF.month]
    mov edx, [rbp - DCT_F + DtF.day]
    call dt_weekday
    lea rcx, [rel date_day_names]
    mov eax, [rcx + rax*4]
    mov [rbp - DCT_BUF], eax
    mov eax, [rbp - DCT_F + DtF.month]
    lea rcx, [rel date_month_names]
    mov eax, [rcx + rax*4 - 4]
    mov [rbp - DCT_BUF + 4], eax
    lea rdi, [rbp - DCT_BUF + 8]
    mov esi, [rbp - DCT_F + DtF.day]
    call dt_put2
    cmp byte [rdi - 2], '0'
    jne .two_digits
    mov byte [rdi - 2], ' '
.two_digits:
    mov byte [rdi], ' '
    inc rdi
    lea rsi, [rbp - DCT_F]
    mov edx, 3
    call dt_put_hms
    mov byte [rdi], ' '
    inc rdi
    mov esi, [rbp - DCT_F + DtF.year]
    mov ecx, 4
    call dt_put_digits
    lea rdi, [rbp - DCT_BUF]
    mov esi, 24
    call str_new
    leave
    ret
END_FUNC date_ctime

;; date_strftime(rdi = args, rsi = how many) -> rax = str
;; Fails: 0
;; A datetime inherits this, so the time tuple is asked of self.
DSE_FMT   equ 8
DSE_TUPLE equ 16
DSE_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL date_strftime, DSE_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rbp - DSE_FMT]
    call dt_format_arg
    ERR_M1 .fail
    mov rdi, rbx
    mov esi, DTN_timetuple
    xor edx, edx
    xor ecx, ecx
    call dt_call_method
    ERR_NULL .fail
    mov [rbp - DSE_TUPLE], rax
    mov rdi, rbx
    mov rsi, [rbp - DSE_FMT]
    mov rdx, rax
    mov rcx, rbx
    call dt_strftime            ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, [rbp - DSE_TUPLE]
    DECREF_V rdi, rcx
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC date_strftime

;; dt_format_arg(rdi = arguments past self, rsi = how many, rdx = where the one
;;               strftime() takes goes) -> rax = 0
;; Fails: -1
DFA_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC dt_format_arg, DFA_FRAME
    push rbx
    mov rbx, rdx
    mov rcx, rdx
    lea rdx, [rel date_strftime_spec]
    call clinic_bind
    ERR_M1 .out
    mov rdx, [rbx]
    mov esi, 1
    CSTRING rdi, "strftime"
    call dt_need_str            ; err: -1 is the answer then
.out:
    pop rbx
    leave
    ret
END_FUNC dt_format_arg

;; date_format(rdi = args, rsi = how many) -> rax = str, of __format__()
;; Fails: 0
DEF_FUNC date_format, 8                 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    CSTRING rdi, "__format__"
    dec rsi
    mov edx, 1
    call dt_count_args
    ERR_M1 .fail
    mov rdx, [rbx + ARG1]
    mov esi, 1
    CSTRING rdi, "__format__"
    call dt_need_str
    ERR_M1 .fail
    mov rdx, [rbx + ARG1]
    mov rdi, [rbx]
    cmp qword [rdx + PyStrObject.ob_size], 0
    je .empty
    mov esi, DTN_strftime
    lea rdx, [rbx + ARG1]
    mov ecx, 1
    call dt_call_method         ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.empty:
    call obj_str                ; err: 0 is the answer then
    jmp .out
.fail:
    RET_NULL
    jmp .out
END_FUNC date_format

;; ############################################################################
;;                       METHODS
;; ############################################################################

;; date_year(rdi = a date or datetime) -> rax = int
;; ABI: leaf
DEF_FUNC_BARE_LOCAL date_year
    movzx eax, word [rdi + PyDt.year]
    xchg al, ah
    mov rcx, V_INT(0)
    add rax, rcx
    ret
END_FUNC date_year

;; date_month(rdi = a date or datetime) -> rax = int
;; ABI: leaf
DT_GETTER date_month, month
;; date_day(rdi = a date or datetime) -> rax = int
;; ABI: leaf
DT_GETTER date_day, day

;; date_timetuple(rdi = args) -> rax = a time.struct_time
;; Fails: 0
DTT_F     equ 72
DTT_FRAME equ 80                ; + 0 pushes = 80, 16-aligned
DEF_FUNC_LOCAL date_timetuple, DTT_FRAME
    mov rdi, [rdi]
    lea rsi, [rbp - DTT_F]
    call dt_load
    lea rdi, [rbp - DTT_F]
    mov esi, -1
    call dt_struct_time         ; err: 0 is the answer then
    leave
    ret
END_FUNC date_timetuple

;; date_toordinal(rdi = args) -> rax = int
DEF_FUNC_LOCAL date_toordinal
    mov rdi, [rdi]
    call date_ordinal
    DT_INT rcx, rax
    mov rax, rcx
    leave
    ret
END_FUNC date_toordinal

;; date_weekday(rdi = args) -> rax = int, 0 for Monday
DEF_FUNC_LOCAL date_weekday
    mov rdi, [rdi]
    call date_ordinal
    add eax, 6
    xor edx, edx
    mov ecx, 7
    div ecx
    DT_INT rax, rdx
    leave
    ret
END_FUNC date_weekday

;; date_isoweekday(rdi = args) -> rax = int, 1 for Monday
DEF_FUNC_LOCAL date_isoweekday
    call date_weekday
    inc rax
    leave
    ret
END_FUNC date_isoweekday

;; date_replace(rdi = args, rsi = how many) -> rax = the date with some fields
;;   changed
;; Fails: 0
DRL_SLOTS equ 24
DRL_TYPE  equ 32
DRL_F     equ 104
DRL_FRAME equ 104               ; + 1 push = 112, 16-aligned
DEF_FUNC_LOCAL date_replace, DRL_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rel date_replace_spec]
    lea rcx, [rbp - DRL_SLOTS]
    mov r8d, 3
    call dt_bind
    ERR_M1 .fail
    mov rax, [rbx + PyObject.ob_type]
    mov [rbp - DRL_TYPE], rax
    mov rdi, rbx
    lea rsi, [rbp - DRL_F]
    call dt_load
    lea rdi, [rbp - DRL_SLOTS]
    lea rsi, [rbp - DRL_F]
    mov edx, 3
    call dt_ints
    ERR_M1 .fail
    lea rdi, [rbp - DRL_TYPE]
    lea rsi, [rbp - DRL_F]
    call date_as_class          ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC date_replace

;; date_reduce(rdi = args) -> rax = (type, (state,))
DEF_FUNC_LOCAL date_reduce
    mov rdi, [rdi]
    mov esi, DT_DATE
    mov edx, 2
    call dt_state
    leave
    ret
END_FUNC date_reduce

;; ############################################################################
;;                       ISO CALENDAR DATES
;; ############################################################################

;; iso_make(rdi, rsi, rdx = year, week, weekday) -> rax = an IsoCalendarDate
IMK_WEEK  equ 8
IMK_DAY   equ 16
IMK_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL iso_make, IMK_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - IMK_WEEK], rsi
    mov [rbp - IMK_DAY], rdx
    mov edi, PyTupleObject_size + 3*8
    lea rsi, [rel iso_calendar_type]
    call gc_alloc
    mov qword [rax + PyTupleObject.ob_size], 3
    mov qword [rax + PyTupleObject.ob_hash], -1
    lea rcx, [rax + PyTupleObject_size]
    mov [rax + PyTupleObject.ob_item], rcx
    DT_INT rdx, rbx
    mov [rcx], rdx
    DT_INT rdx, [rbp - IMK_WEEK]
    mov [rcx + 8], rdx
    DT_INT rdx, [rbp - IMK_DAY]
    mov [rcx + 16], rdx
    mov rbx, rax
    mov rdi, rax
    call gc_track
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC iso_make

;; iso_construct(rdi = type, rsi = arguments, rdx = how many) -> rax = an
;;   IsoCalendarDate
;; Fails: 0
ICO_SLOTS equ 24
ICO_INTS  equ 48
ICO_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL iso_construct, ICO_FRAME
    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rel iso_spec]
    lea rcx, [rbp - ICO_SLOTS]
    call clinic_bind
    ERR_M1 .fail
    lea rdi, [rbp - ICO_SLOTS]
    lea rsi, [rbp - ICO_INTS]
    mov edx, 3
    call dt_ints
    ERR_M1 .fail
    mov rdi, [rbp - ICO_INTS]
    mov rsi, [rbp - ICO_INTS + 8]
    mov rdx, [rbp - ICO_INTS + 16]
    call iso_make
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC iso_construct

;; iso_new(rdi = args, rsi = how many) -> rax = IsoCalendarDate.__new__()'s
;;   answer
;; Fails: 0
DEF_FUNC_LOCAL iso_new
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel iso_calendar_type]
    call new_check_class
    ERR_NULL .out
    lea rsi, [rbx + ARG1]
    lea rdx, [r12 - 1]
    call iso_construct          ; err: 0 is the answer then
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC iso_new

;; date_isocalendar(rdi = args) -> rax = its ISO year, week and weekday
DCA_ORD   equ 8
DCA_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL date_isocalendar, DCA_FRAME
    push rbx
    mov rdi, [rdi]
    movzx ebx, word [rdi + PyDt.year]
    rol bx, 8
    call date_ordinal
    mov [rbp - DCA_ORD], rax
    ; The ISO year is the last one whose first Monday is not after it; only
    ; the one before and the one after the year itself can be.
    lea edi, [rbx + 1]
    call dt_iso_week1
    inc ebx
    cmp [rbp - DCA_ORD], rax
    jge .found
    dec ebx
    mov edi, ebx
    call dt_iso_week1
    cmp [rbp - DCA_ORD], rax
    jge .found
    dec ebx
    mov edi, ebx
    call dt_iso_week1           ; year 1 starts on a Monday: never year 0
.found:
    mov rcx, [rbp - DCA_ORD]
    sub rcx, rax
    mov eax, ecx
    xor edx, edx
    mov ecx, 7
    div ecx
    lea esi, [rax + 1]
    inc edx
    mov edi, ebx
    call iso_make
    pop rbx
    leave
    ret
END_FUNC date_isocalendar

;; iso_repr(rdi = an IsoCalendarDate) -> rax = str
;; Fails: 0
ISR_ARGS  equ 32
ISR_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL iso_repr, ISR_FRAME
    mov rax, [rdi + PyObject.ob_type]
    mov [rbp - ISR_ARGS], rax
    mov rdi, [rdi + PyTupleObject.ob_item]
    mov rax, [rdi]
    mov [rbp - ISR_ARGS + 8], rax
    mov rax, [rdi + 8]
    mov [rbp - ISR_ARGS + 16], rax
    mov rax, [rdi + 16]
    mov [rbp - ISR_ARGS + 24], rax
    CSTRING rdi, "%N(year=%R, week=%R, weekday=%R)"
    lea rsi, [rbp - ISR_ARGS]
    call str_vformat            ; err: 0 is the answer then
    leave
    ret
END_FUNC iso_repr

;; iso_reduce(rdi = args) -> rax = (tuple, ((year, week, weekday),))
DEF_FUNC_LOCAL iso_reduce
    push rbx
    push r12
    mov rbx, [rdi]
    mov edi, 3
    call tuple_new
    mov r12, rax
    mov rdi, [rax + PyTupleObject.ob_item]
    mov rsi, [rbx + PyTupleObject.ob_item]
    mov ecx, 3
    rep movsq                   ; three ints that fit a Value
    mov edi, 1
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov [rcx], r12
    mov r12, rax
    mov edi, 2
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    lea rdx, [rel tuple_type]   ; immortal
    mov [rcx], rdx
    mov [rcx + 8], r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC iso_reduce

;; ISO_GETTER name, index -- name(rdi = an IsoCalendarDate) -> rax = int
%macro ISO_GETTER 2
DEF_FUNC_BARE_LOCAL %1
    mov rax, [rdi + PyTupleObject.ob_item]
    mov rax, [rax + %2*8]
    ret
END_FUNC %1
%endmacro
;; iso_year(rdi = an IsoCalendarDate) -> rax = int
;; ABI: leaf
ISO_GETTER iso_year, 0
;; iso_week(rdi = an IsoCalendarDate) -> rax = int
;; ABI: leaf
ISO_GETTER iso_week, 1
;; iso_weekday(rdi = an IsoCalendarDate) -> rax = int
;; ABI: leaf
ISO_GETTER iso_weekday, 2

;; iso_init_type() -> nothing; a tuple in all but name
DEF_FUNC_LOCAL iso_init_type, 8         ; + 1 push = 16, 16-aligned
    push rbx
    lea rax, [rel tuple_type]
    lea rdi, [rel iso_calendar_type]
    mov rcx, [rax + PyTypeObject.tp_iter]
    mov [rdi + PyTypeObject.tp_iter], rcx
    mov rcx, [rax + PyTypeObject.tp_hash]
    mov [rdi + PyTypeObject.tp_hash], rcx
    mov rcx, [rax + PyTypeObject.tp_richcompare]
    mov [rdi + PyTypeObject.tp_richcompare], rcx
    mov rcx, [rax + PyTypeObject.tp_as_sequence]
    mov [rdi + PyTypeObject.tp_as_sequence], rcx
    mov rcx, [rax + PyTypeObject.tp_as_mapping]
    mov [rdi + PyTypeObject.tp_as_mapping], rcx
    call dict_new
    mov rbx, rax
    mov rdi, rax
    lea rsi, [rel iso_new]
    call add_new_staticmethod
    ADD_FN_N mn___reduce__, iso_reduce, 1, 1
    ADD_DUNDER mn___repr__, iso_calendar_method_repr, 1
    DT_GETSET date_n_year, iso_year
    DT_GETSET date_n_week, iso_week
    DT_GETSET date_n_weekday, iso_weekday
    CSTRING rdi, "__doc__"
    lea rsi, [rel iso_doc]
    mov rdx, rbx
    call core_publish_str
    lea rdi, [rel iso_calendar_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
    pop rbx
    leave
    ret
END_FUNC iso_init_type

;; date_init_type() -> nothing; fills in the type's dict
DEF_FUNC date_init_type, 8              ; + 1 push = 16, 16-aligned
    push rbx
    call iso_init_type
    call dict_new
    mov rbx, rax
    mov rdi, rax
    lea rsi, [rel date_new]
    call add_new_staticmethod
    ADD_CLASSMETHOD_N date_n_fromtimestamp, date_fromtimestamp, 2, 2
    ADD_CLASSMETHOD_N date_n_fromordinal, date_fromordinal, 1, -1
    ADD_CLASSMETHOD_N date_n_fromisoformat, date_fromisoformat, 2, 2
    ADD_CLASSMETHOD_NK date_n_fromisocalendar, date_fromisocalendar, 1
    ADD_CLASSMETHOD_N date_n_today, date_today, 1, 1
    ADD_FN_N date_n_ctime, date_ctime, 1, 1
    ADD_FN_NK date_n_strftime, date_strftime, 1, -1
    ADD_FN_N mn___format__, date_format, 1, -1
    ADD_FN_N date_n_timetuple, date_timetuple, 1, 1
    ADD_FN_N date_n_isocalendar, date_isocalendar, 1, 1
    ADD_FN_N date_n_isoformat, date_isoformat, 1, 1
    ADD_FN_N date_n_isoweekday, date_isoweekday, 1, 1
    ADD_FN_N date_n_toordinal, date_toordinal, 1, 1
    ADD_FN_N date_n_weekday, date_weekday, 1, 1
    ADD_FN_NK date_n_replace, date_replace, 1, -1
    ADD_FN_N mn___reduce__, date_reduce, 1, 1
    DT_COMMON_DUNDERS date
    ADD_FN_N mn___getattribute__, object_method_getattribute, 2, 2
    ADD_DUNDER mn___add__, date_method_add, 2
    ADD_DUNDER mn___radd__, date_method_radd, 2
    ADD_DUNDER mn___sub__, date_method_sub, 2
    ADD_DUNDER mn___rsub__, date_method_rsub, 2
    DT_GETSET date_n_year, date_year
    DT_GETSET date_n_month, date_month
    DT_GETSET date_n_day, date_day
    CSTRING rdi, "__doc__"
    lea rsi, [rel date_doc]
    mov rdx, rbx
    call core_publish_str
    lea rdi, [rel date_type]
    lea rsi, [rel date_min]
    mov edx, DT_DATE
    call dt_make                ; err: in range
    DT_CONST "min"
    lea rdi, [rel date_type]
    lea rsi, [rel date_max]
    mov edx, DT_DATE
    call dt_make                ; err: in range
    DT_CONST "max"
    lea rdi, [rel timedelta_type]
    mov esi, 1
    xor edx, edx
    xor ecx, ecx
    call delta_make             ; err: in range
    DT_CONST "resolution"
    lea rdi, [rel date_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
    pop rbx
    leave
    ret
END_FUNC date_init_type

section .rodata
CLINIC_SPEC date_spec, "", 0, 3, 3, 3, "year", "month", "day"
CLINIC_SPEC date_replace_spec, "replace", 0, 0, 3, 3, "year", "month", "day"
CLINIC_SPEC date_iso_spec, "fromisocalendar", 0, 3, 3, 3, "year", "week", "day"
CLINIC_SPEC date_strftime_spec, "strftime", 0, 1, 1, 1, "format"
CLINIC_SPEC iso_spec, "IsoCalendarDate", 0, 3, 3, 3, "year", "week", "weekday"
align 8
global date_min
global date_max
date_min: dq 1, 1, 1, 0, 0, 0, 0, 0, 0
date_max: dq 9999, 12, 31, 23, 59, 59, 999999, 0, 0
date_day_names:   db "Mon Tue Wed Thu Fri Sat Sun "
date_month_names: db "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec "
date_doc: db "date(year, month, day) --> date object", 0
iso_doc:
    db "The result of date.isocalendar() or datetime.isocalendar()", 10, 10
    db "This object may be accessed either as a tuple of", 10
    db "  ((year, week, weekday)", 10
    db "or via the object attributes as named in the above tuple.", 0
date_tp_name:    db "datetime.date", 0
iso_tp_name:     db "datetime.IsoCalendarDate", 0
date_n_year:     db "year", 0
date_n_month:    db "month", 0
date_n_day:      db "day", 0
date_n_week:     db "week", 0
date_n_weekday:  db "weekday", 0
date_n_fromtimestamp: db "fromtimestamp", 0
date_n_fromordinal: db "fromordinal", 0
date_n_fromisoformat: db "fromisoformat", 0
date_n_fromisocalendar: db "fromisocalendar", 0
date_n_today:    db "today", 0
date_n_ctime:    db "ctime", 0
date_n_strftime: db "strftime", 0
date_n_timetuple: db "timetuple", 0
date_n_isocalendar: db "isocalendar", 0
date_n_isoformat: db "isoformat", 0
date_n_isoweekday: db "isoweekday", 0
date_n_toordinal: db "toordinal", 0
date_n_replace:  db "replace", 0

section .data
align 8
date_numbers:
istruc PyNumberMethods
    at PyNumberMethods.nb_add,      dq date_add
    at PyNumberMethods.nb_subtract, dq date_subtract
iend

DT_TYPE date_type, date_tp_name, PyDt_size, dt_dealloc, date_repr, date_str, date_hash, date_richcompare, date_construct, date_numbers, 0, TYPE_FLAG_BASETYPE | TYPE_FLAG_OWN_FORMAT, dt_traverse, dt_clear
DT_TYPE iso_calendar_type, iso_tp_name, PyTupleObject_size, tuple_dealloc, iso_repr, iso_repr, 0, 0, iso_construct, 0, tuple_type, TYPE_FLAG_HAVE_GC | TYPE_FLAG_TUPLE_SUBCLASS | TYPE_FLAG_SEQUENCE | TYPE_FLAG_FINAL, tuple_traverse, 0
