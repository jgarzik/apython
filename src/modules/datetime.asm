; datetime.asm - the native _datetime module: the calendar, the pieces its
; types are built and printed with, and the module itself.
;
; The types are in datetime_delta.asm, datetime_date.asm, datetime_time.asm,
; datetime_both.asm and datetime_tz.asm.

%include "macros.inc"
%include "object.inc"
%include "clinic.inc"
%include "datetime.inc"

extern int_type
extern clinic_bind
extern ap_strcmp
extern bool_false
extern bool_true
extern builtin_sub_alloc
extern bytes_from_data
extern bytes_hash_raw
extern bytes_type
extern core_publish
extern core_publish_str
extern date_init_type
extern date_type
extern datetime_init_type
extern datetime_type
extern delta_make
extern dict_new
extern dtime_init_type
extern dtime_type
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_format
extern float_to_f64
extern float_type
extern gc_dealloc
extern gc_visit_subclass
extern import_module
extern module_new
extern obj_as_c_long
extern obj_as_index
extern obj_call_n
extern obj_decref
extern obj_hash
extern pk_getattr
extern set_oserror
extern str_concat
extern str_from_cstr_heap
extern str_intern_cstr
extern str_new
extern str_type
extern str_vformat
extern timedelta_init_type
extern timedelta_type
extern timezone_init_type
extern timezone_new_checked
extern timezone_type
extern timezone_utc
extern tuple_new
extern type_is_subtype
extern tzinfo_init_type
extern tzinfo_type
extern value_type

extern __errno_location
extern gmtime_r
extern localtime_r

section .text

;; ############################################################################
;;                       THE CALENDAR
;; ############################################################################

;; dt_is_leap(edi = a year) -> eax = 1 or 0; keeps esi and edi
;; ABI: leaf
DEF_FUNC_BARE_LOCAL dt_is_leap
    test edi, 3
    jnz .no
    mov eax, edi
    cdq
    mov ecx, 100
    idiv ecx
    test edx, edx
    jnz .yes
    test eax, 3                 ; a whole century: every fourth one is
    jz .yes
.no:
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret
END_FUNC dt_is_leap

;; dt_days_in_month(edi = year, esi = month) -> eax; keeps esi and edi
DEF_FUNC_LOCAL dt_days_in_month
    call dt_is_leap
    cmp esi, 2
    je .february
    lea rcx, [rel dt_month_days]
    movzx eax, byte [rcx + rsi]
    leave
    ret
.february:
    add eax, 28
    leave
    ret
END_FUNC dt_days_in_month

;; dt_ymd_to_ord(edi = year from 1, esi = month, edx = day) -> eax = the
;;   proleptic Gregorian ordinal, where 1 is 0001-01-01
;; ABI: leaf
DEF_FUNC_BARE dt_ymd_to_ord
    mov r8d, edx
    lea rcx, [rel dt_days_before]
    movzx ecx, word [rcx + rsi*2]
    add r8d, ecx
    lea r9d, [rdi - 1]          ; whole years gone by
    imul eax, r9d, 365
    add r8d, eax
    mov eax, r9d
    shr eax, 2
    add r8d, eax
    mov eax, r9d
    xor edx, edx
    mov ecx, 100
    div ecx
    sub r8d, eax
    mov r10d, edx               ; years into the century
    mov r11d, eax               ; centuries
    shr eax, 2
    add r8d, eax
    cmp esi, 3
    jb .done
    test edi, 3
    jnz .done
    cmp r10d, 99
    jne .leap
    and r11d, 3
    cmp r11d, 3
    jne .done
.leap:
    inc r8d
.done:
    mov eax, r8d
    ret
END_FUNC dt_ymd_to_ord

;; dt_ord_to_ymd(edi = an ordinal from 1) -> eax = year, ecx = month, edx = day
;; Counts from the first of March of year 0, so that a leap day ends a year.
;; ABI: leaf
DEF_FUNC_BARE dt_ord_to_ymd
    lea eax, [rdi + 305]
    xor edx, edx
    mov ecx, 146097
    div ecx
    imul r8d, eax, 400          ; r8 = the year
    mov r9d, edx                ; r9 = the day of the 400-year cycle
    mov r10d, edx
    mov eax, edx
    xor edx, edx
    mov ecx, 1460
    div ecx
    sub r10d, eax
    mov eax, r9d
    xor edx, edx
    mov ecx, 36524
    div ecx
    add r10d, eax
    xor edx, edx
    cmp r9d, 146096
    sete dl
    sub r10d, edx
    mov eax, r10d
    xor edx, edx
    mov ecx, 365
    div ecx                     ; eax = the year of the cycle
    add r8d, eax
    imul ecx, eax, 365
    sub r9d, ecx
    mov ecx, eax
    shr ecx, 2
    sub r9d, ecx
    xor edx, edx
    mov ecx, 100
    div ecx
    add r9d, eax                ; r9 = the day of the year from March
    lea eax, [r9 + r9*4 + 2]
    xor edx, edx
    mov ecx, 153
    div ecx
    mov r10d, eax               ; r10 = the month from March
    imul eax, eax, 153
    add eax, 2
    xor edx, edx
    mov ecx, 5
    div ecx
    sub r9d, eax
    lea edx, [r9 + 1]
    lea ecx, [r10 + 3]
    cmp ecx, 12
    jbe .this_year
    sub ecx, 12
    inc r8d
.this_year:
    mov eax, r8d
    ret
END_FUNC dt_ord_to_ymd

;; dt_weekday(edi = year, esi = month, edx = day) -> eax = 0 for Monday
DEF_FUNC dt_weekday
    call dt_ymd_to_ord
    add eax, 6
    xor edx, edx
    mov ecx, 7
    div ecx
    mov eax, edx
    leave
    ret
END_FUNC dt_weekday

;; dt_iso_week1(edi = a year from 1) -> eax = the ordinal of the Monday its
;;   first ISO week starts with
DEF_FUNC dt_iso_week1
    mov esi, 1
    mov edx, 1
    call dt_ymd_to_ord
    mov r8d, eax
    add eax, 6
    xor edx, edx
    mov ecx, 7
    div ecx
    mov eax, r8d
    sub eax, edx
    cmp edx, 3                  ; after Thursday it is last year's week
    jbe .done
    add eax, 7
.done:
    leave
    ret
END_FUNC dt_iso_week1

;; dt_iso_to_ymd(rdi = a DtF whose year, month and day are an ISO year, week
;;               and weekday) -> eax = 0 with the date in their place, -4 for a
;;   year out of range, -2 for a week, -3 for a day
DEF_FUNC dt_iso_to_ymd, 8               ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + DtF.year]
    lea rax, [rdi - 1]
    cmp rax, 9999
    jae .bad_year
    mov rax, [rbx + DtF.month]
    dec rax
    cmp rax, 52
    jb .week_ok
    jne .bad_week
    ; Only a year that has a week 53 takes one: it starts on a Thursday, or on
    ; a Wednesday and is a leap year.
    mov esi, 1
    mov edx, 1
    call dt_weekday
    cmp eax, 3
    je .week_ok
    cmp eax, 2
    jne .bad_week
    mov edi, [rbx + DtF.year]
    call dt_is_leap
    test eax, eax
    jz .bad_week
.week_ok:
    mov rax, [rbx + DtF.day]
    dec rax
    cmp rax, 7
    jae .bad_day
    mov edi, [rbx + DtF.year]
    call dt_iso_week1
    mov ecx, [rbx + DtF.month]
    dec ecx
    imul ecx, ecx, 7
    add eax, ecx
    add eax, [rbx + DtF.day]
    lea edi, [rax - 1]
    xor eax, eax
    test edi, edi
    jle .before                 ; ISO year 1 can start before any date does
    call dt_ord_to_ymd
    mov [rbx + DtF.year], rax
    mov [rbx + DtF.month], rcx
    mov [rbx + DtF.day], rdx
    xor eax, eax
.out:
    pop rbx
    leave
    ret
.before:
    mov [rbx + DtF.year], rax
    mov qword [rbx + DtF.month], 12
    add edi, 31
    mov [rbx + DtF.day], rdi
    jmp .out
.bad_year:
    mov eax, -4
    jmp .out
.bad_week:
    mov eax, -2
    jmp .out
.bad_day:
    mov eax, -3
    jmp .out
END_FUNC dt_iso_to_ymd

;; ############################################################################
;;                       TAKING APART AND BUILDING
;; ############################################################################

;; dt_type_is(rdi = Value, rsi = a type) -> eax = 1 for an instance of it or
;;   of a subclass, else 0
DEF_FUNC_BARE dt_type_is
    V_TEST_PTR rdi, rax
    ja .no
    mov rdi, [rdi + PyObject.ob_type]
    cmp rdi, rsi
    jne type_is_subtype
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret
END_FUNC dt_type_is

;; dt_load(rdi = a date, time or datetime, rsi = a DtF) -> nothing
;; ABI: leaf
DEF_FUNC_BARE dt_load
    movzx eax, word [rdi + PyDt.year]
    xchg al, ah
    mov [rsi + DtF.year], rax
    movzx eax, byte [rdi + PyDt.month]
    mov [rsi + DtF.month], rax
    movzx eax, byte [rdi + PyDt.day]
    mov [rsi + DtF.day], rax
    movzx eax, byte [rdi + PyDt.hour]
    mov [rsi + DtF.hour], rax
    movzx eax, byte [rdi + PyDt.minute]
    mov [rsi + DtF.minute], rax
    movzx eax, byte [rdi + PyDt.second]
    mov [rsi + DtF.second], rax
    mov eax, [rdi + PyDt.microsecond - 1]
    bswap eax
    and eax, 0xFFFFFF
    mov [rsi + DtF.us], rax
    mov rax, [rdi + PyDt.tzinfo]
    mov [rsi + DtF.tz], rax
    movzx eax, byte [rdi + PyDt.fold]
    mov [rsi + DtF.fold], rax
    ret
END_FUNC dt_load

;; dt_check_tz(rdi = Value, or 0) -> rax = 0 if it can be a tzinfo argument
;; Fails: -1
DEF_FUNC dt_check_tz, 8                 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    test rdi, rdi
    jz .ok
    IS_NONE rdi
    je .ok
    lea rsi, [rel tzinfo_type]
    call dt_type_is
    test eax, eax
    jz .bad
.ok:
    xor eax, eax
    pop rbx
    leave
    ret
.bad:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "tzinfo argument must be None or of a tzinfo subclass, not type '%T'"
    mov rdx, rbx
    call exc_format
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC dt_check_tz

;; dt_check(rdi = a DtF, esi = DT_DATE, DT_TIME or DT_BOTH) -> rax = 0
;; Fails: -1
DCH_PARTS equ 8
DCH_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL dt_check, DCH_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - DCH_PARTS], rsi
    test esi, DT_DATE
    jz .time
    mov rdi, [rbx + DtF.year]
    lea rax, [rdi - 1]
    cmp rax, 9999
    jae .bad_year
    mov rsi, [rbx + DtF.month]
    lea rax, [rsi - 1]
    cmp rax, 12
    jae .bad_month
    mov rax, [rbx + DtF.day]
    dec rax
    cmp rax, 28
    jb .time
    call dt_days_in_month
    mov rcx, [rbx + DtF.day]
    dec rcx
    cmp rcx, rax
    jae .bad_day
.time:
    test byte [rbp - DCH_PARTS], DT_TIME
    jz .ok
    cmp qword [rbx + DtF.hour], 24
    jae .bad_hour
    cmp qword [rbx + DtF.minute], 60
    jae .bad_minute
    cmp qword [rbx + DtF.second], 60
    jae .bad_second
    cmp qword [rbx + DtF.us], 1000000
    jae .bad_us
    cmp qword [rbx + DtF.fold], 2
    jae .bad_fold
    mov rdi, [rbx + DtF.tz]
    pop rbx
    leave
    jmp dt_check_tz
.ok:
    xor eax, eax
.out:
    pop rbx
    leave
    ret
.bad_year:
    mov rdx, rdi
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "year %d is out of range"
    call exc_format
    jmp .fail
.bad_month:
    FAIL exc_ValueError_type, "month must be in 1..12", .fail
.bad_day:
    FAIL exc_ValueError_type, "day is out of range for month", .fail
.bad_hour:
    FAIL exc_ValueError_type, "hour must be in 0..23", .fail
.bad_minute:
    FAIL exc_ValueError_type, "minute must be in 0..59", .fail
.bad_second:
    FAIL exc_ValueError_type, "second must be in 0..59", .fail
.bad_us:
    FAIL exc_ValueError_type, "microsecond must be in 0..999999", .fail
.bad_fold:
    SET_EXC exc_ValueError_type, "fold must be either 0 or 1"
.fail:
    mov rax, -1
    jmp .out
END_FUNC dt_check

;; dt_make(rdi = type, rsi = a DtF, edx = the half it is about)
;;   -> rax = a new instance, with no constructor called
;; Fails: 0
DMK_TYPE  equ 8
DMK_PARTS equ 16
DMK_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC dt_make, DMK_FRAME
    push rbx
    mov rbx, rsi
    mov [rbp - DMK_TYPE], rdi
    mov [rbp - DMK_PARTS], rdx
    mov rdi, rsi
    mov esi, edx
    call dt_check
    ERR_M1 .fail
    mov rdi, [rbp - DMK_TYPE]
    call builtin_sub_alloc
    test byte [rbp - DMK_PARTS], DT_DATE
    jz .time
    mov ecx, [rbx + DtF.year]
    xchg cl, ch
    mov [rax + PyDt.year], cx
    mov ecx, [rbx + DtF.month]
    mov [rax + PyDt.month], cl
    mov ecx, [rbx + DtF.day]
    mov [rax + PyDt.day], cl
.time:
    test byte [rbp - DMK_PARTS], DT_TIME
    jz .out
    mov ecx, [rbx + DtF.hour]
    mov [rax + PyDt.hour], cl
    mov ecx, [rbx + DtF.minute]
    mov [rax + PyDt.minute], cl
    mov ecx, [rbx + DtF.second]
    mov [rax + PyDt.second], cl
    mov ecx, [rbx + DtF.us]
    mov [rax + PyDt.microsecond + 2], cl
    mov [rax + PyDt.microsecond + 1], ch
    shr ecx, 16
    mov [rax + PyDt.microsecond], cl
    mov ecx, [rbx + DtF.fold]
    mov [rax + PyDt.fold], cl
    mov rcx, [rbx + DtF.tz]
    test rcx, rcx
    jz .out
    IS_NONE rcx
    je .out
    INCREF_OBJ rcx, rdx
    mov [rax + PyDt.tzinfo], rcx
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC dt_make

;; dt_make_like(rdi = class, rsi = a DtF, edx = the half it is about) -> rax =
;;   a new one
;; Fails: 0
;; A subclass's own constructor is called, as type(self)(...) would.
DML_CLS   equ 8
DML_ARGS  equ 80                ; nine Values
DML_NAMES equ 88
DML_FRAME equ 88                ; + 1 push = 96, 16-aligned
DEF_FUNC dt_make_like, DML_FRAME
    push rbx
    CMP_SYM rdi, date_type
    je .ours
    CMP_SYM rdi, dtime_type
    je .ours
    CMP_SYM rdi, datetime_type
    je .datetime
    mov [rbp - DML_CLS], rdi
    xor ebx, ebx                ; how many arguments
    xor ecx, ecx                ; where in the DtF
    mov r8d, 7
    test edx, DT_DATE
    jnz .has_date
    mov ecx, 3
.has_date:
    test edx, DT_TIME
    jnz .number
    mov r8d, 3
.number:
    DT_INT rax, [rsi + rcx*8]
    mov [rbp - DML_ARGS + rbx*8], rax
    inc ebx
    inc ecx
    cmp ecx, r8d
    jb .number
    test edx, DT_TIME
    jz .plain
    mov rax, [rsi + DtF.tz]
    test rax, rax
    jnz .have_tz
    LOAD_NONE rax
.have_tz:
    mov [rbp - DML_ARGS + rbx*8], rax
    inc ebx
    mov rax, [rsi + DtF.fold]
    test rax, rax
    jz .plain
    DT_INT rcx, rax
    mov [rbp - DML_ARGS + rbx*8], rcx
    inc ebx
    mov edi, 1
    call tuple_new
    mov [rbp - DML_NAMES], rax
    mov rcx, [rel dt_names + DTN_fold*8]
    INCREF_OBJ rcx, rdx
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx], rcx
    mov [gs:ThreadState.kw_names_pending], rax
    mov rdi, [rbp - DML_CLS]
    lea rsi, [rbp - DML_ARGS]
    mov edx, ebx
    call obj_call_n             ; err: 0 is the answer then
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rbx, rax
    mov rdi, [rbp - DML_NAMES]
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret
.plain:
    mov rdi, [rbp - DML_CLS]
    lea rsi, [rbp - DML_ARGS]
    mov edx, ebx
    call obj_call_n             ; err: 0 is the answer then
    pop rbx
    leave
    ret
.datetime:
    mov edx, DT_BOTH
.ours:
    pop rbx
    leave
    jmp dt_make
END_FUNC dt_make_like

;; dt_int(rdi = Value) -> rax = it as a C int, rdx = 0
;; Fails: rdx = -1
DEF_FUNC dt_int
    call obj_as_c_long          ; err: rdx is negative then
    test rdx, rdx
    js .out
    movsxd rcx, eax
    cmp rcx, rax
    jne .range
.out:
    leave
    ret
.range:
    test rax, rax
    js .small
    FAIL exc_OverflowError_type, "signed integer is greater than maximum", .fail
.small:
    SET_EXC exc_OverflowError_type, "signed integer is less than minimum"
.fail:
    mov rdx, -1
    leave
    ret
END_FUNC dt_int

;; dt_ints(rdi = Values, 0 for one not given, rsi = where the integers go,
;;         edx = how many) -> rax = 0; one not given is left as it was
;; Fails: -1
DEF_FUNC dt_ints
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    xor r14d, r14d
.next:
    mov rdi, [rbx + r14*8]
    test rdi, rdi
    jz .skip
    call dt_int                 ; err: rdx is negative then
    test rdx, rdx
    js .fail
    mov [r12 + r14*8], rax
.skip:
    inc r14d
    cmp r14d, r13d
    jb .next
    xor eax, eax
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fail:
    mov rax, -1
    jmp .out
END_FUNC dt_ints

;; dt_bind(rdi = arguments, rsi = how many, rdx = a ClinicSpec, rcx = its slots,
;;         r8d = how many of the first parameters are ints) -> rax = 0
;; Fails: -1
;; PyArg_ParseTupleAndKeywords converts as it goes, so a positional argument
;; that is no int is reported before a later one that is missing.
DBI_ARGS  equ 8
DBI_POS   equ 16
DBI_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC dt_bind, DBI_FRAME
    push rbx
    mov [rbp - DBI_ARGS], rdi
    mov ebx, r8d
    xor eax, eax
    cmp rsi, [rdx + ClinicSpec.total]
    ja .counted                 ; too many comes first of all
    mov rax, rsi
    mov r9, [gs:ThreadState.kw_names_pending]
    test r9, r9
    jz .positional
    sub rax, [r9 + PyTupleObject.ob_size]
.positional:
    xor r9d, r9d
    cmp rax, [rdx + ClinicSpec.maxpos]
    cmova rax, r9
.counted:
    cmp rax, rbx
    cmova rax, rbx
    mov [rbp - DBI_POS], rax
    call clinic_bind            ; err: a conversion error can replace it
    test rax, rax
    jns .out
    xor ebx, ebx
.next:
    cmp rbx, [rbp - DBI_POS]
    jae .fail
    mov rcx, [rbp - DBI_ARGS]
    mov rdi, [rcx + rbx*8]
    call dt_is_int
    test eax, eax
    jz .not_int
    inc ebx
    jmp .next
.not_int:
    mov rcx, [rbp - DBI_ARGS]
    mov rdi, [rcx + rbx*8]
    call obj_as_c_long          ; err: that is the point
.fail:
    mov rax, -1
.out:
    pop rbx
    leave
    ret
END_FUNC dt_bind

;; dt_is_int(rdi = Value) -> eax = 1 if it is an int or of a subclass
DEF_FUNC dt_is_int
    V_IS_INT rdi, rax
    jae .yes
    lea rsi, [rel int_type]
    call dt_type_is
    leave
    ret
.yes:
    mov eax, 1
    leave
    ret
END_FUNC dt_is_int

;; dt_latin1(rdi = a str, rsi = where its bytes go, edx = how many characters
;;           it must have) -> eax = 1 if every one fits a byte, 0 if some do
;;   not and stand as 0xFF, -1 for another length
;; ABI: leaf
DEF_FUNC_BARE_LOCAL dt_latin1
    mov eax, -1
    cmp [rdi + PyStrObject.ob_length], rdx
    jne .done
    mov eax, 1
    lea rdi, [rdi + PyStrObject.data]
.next:
    test edx, edx
    jz .done
    movzx ecx, byte [rdi]
    inc rdi
    cmp cl, 0x80
    jb .store
    cmp cl, 0xC4
    jae .wide
    shl ecx, 6
    movzx r8d, byte [rdi]
    and r8d, 0x3F
    or ecx, r8d
    inc rdi
.store:
    mov [rsi], cl
    inc rsi
    dec edx
    jmp .next
.wide:
    xor eax, eax
    mov ecx, 0xFF
.skip:
    cmp byte [rdi], -64         ; signed: a continuation byte is below it
    jge .store
    inc rdi
    jmp .skip
.done:
    ret
END_FUNC dt_latin1

;; dt_pickled(rdi = Value, esi = the half wanted, rdx = room for ten bytes)
;;   -> rax = 1 with the state copied there, or 0 if the Value is no state
;; Fails: -1
DPK_PARTS equ 8
DPK_OUT   equ 16
DPK_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC dt_pickled, DPK_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - DPK_PARTS], rsi
    mov [rbp - DPK_OUT], rdx
    V_TEST_PTR rdi, rax
    ja .no
    lea rsi, [rel bytes_type]
    call dt_type_is
    test eax, eax
    jz .not_bytes
    mov eax, [rbp - DPK_PARTS]
    lea rcx, [rel dt_state_sizes]
    movzx ecx, byte [rcx + rax]
    cmp [rbx + PyBytesObject.ob_size], rcx
    jne .no
    lea rsi, [rbx + PyBytesObject.data]
    mov rdi, [rbp - DPK_OUT]
    rep movsb
    mov eax, 1
    jmp .sane
.not_bytes:
    mov rdi, rbx
    lea rsi, [rel str_type]
    call dt_type_is
    test eax, eax
    jz .no
    mov rdi, rbx
    mov rsi, [rbp - DPK_OUT]
    mov eax, [rbp - DPK_PARTS]
    lea rcx, [rel dt_state_sizes]
    movzx edx, byte [rcx + rax]
    call dt_latin1
    test eax, eax
    js .no
.sane:
    ; One byte of it can tell a state from an argument that is none: the month,
    ; or the hour of a time.  The fold may be in the top bit.
    mov rdx, [rbp - DPK_OUT]
    mov ecx, [rbp - DPK_PARTS]
    cmp ecx, DT_TIME
    je .hour
    movzx edx, byte [rdx + 2]
    cmp ecx, DT_DATE
    je .month
    and edx, 0x7F
.month:
    dec edx
    cmp edx, 12
    jae .no
    jmp .told
.hour:
    movzx edx, byte [rdx]
    and edx, 0x7F
    cmp edx, 24
    jae .no
.told:
    test eax, eax
    jz .wide
.out:
    pop rbx
    leave
    ret
.no:
    xor eax, eax
    jmp .out
.wide:
    lea rax, [rel dt_part_names]
    mov rdx, [rax + rcx*8]
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "Failed to encode latin1 string when unpickling a %s object. pickle.load(data, encoding='latin1') is assumed."
    call exc_format
    mov rax, -1
    jmp .out
END_FUNC dt_pickled

;; dt_state(rdi = a date, time or datetime, esi = the half it has, edx = the
;;          pickle protocol) -> rax = (type, (bytes,)) or (type, (bytes, tzinfo))
DSE_OBJ   equ 8
DSE_PART  equ 16
DSE_FOLD  equ 24
DSE_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC dt_state, DSE_FRAME
    push rbx
    mov [rbp - DSE_OBJ], rdi
    mov [rbp - DSE_PART], rsi
    movzx eax, byte [rdi + PyDt.fold]
    xor ecx, ecx
    cmp edx, 3
    cmovle eax, ecx
    shl eax, 7
    mov [rbp - DSE_FOLD], rax
    lea rcx, [rel dt_state_sizes]
    movzx esi, byte [rcx + rsi]
    lea rax, [rdi + PyDt.year]
    lea rdi, [rdi + PyDt.hour]
    cmp dword [rbp - DSE_PART], DT_TIME
    cmovne rdi, rax
    call bytes_from_data
    mov rbx, rax
    mov eax, [rbp - DSE_FOLD]
    xor ecx, ecx
    mov edx, 2
    cmp dword [rbp - DSE_PART], DT_TIME
    cmovne ecx, edx
    or [rbx + PyBytesObject.data + rcx], al
    mov rax, [rbp - DSE_OBJ]
    mov edi, 1
    cmp qword [rax + PyDt.tzinfo], 1
    sbb edi, -1                 ; two with a tzinfo, one without
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov [rcx], rbx
    mov rbx, rax
    mov rax, [rbp - DSE_OBJ]
    mov rdx, [rax + PyDt.tzinfo]
    test rdx, rdx
    jz .naive
    INCREF_OBJ rdx, rax
    mov [rcx + 8], rdx
.naive:
    mov edi, 2
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - DSE_OBJ]
    mov rdx, [rdx + PyObject.ob_type]
    INCREF_OBJ rdx, rsi
    mov [rcx], rdx
    mov [rcx + 8], rbx
    pop rbx
    leave
    ret
END_FUNC dt_state

;; dt_from_state(rdi = type, rsi = the state's bytes, rdx = a tzinfo or 0 or
;;               None, ecx = the half it holds) -> rax = a new instance
;; Fails: 0
;; What __reduce__ gives; the numbers in it are taken as they are.
DFS_STATE equ 8
DFS_TZ    equ 16
DFS_PARTS equ 24
DFS_TYPE  equ 32
DFS_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC dt_from_state, DFS_FRAME
    push rbx
    mov [rbp - DFS_TYPE], rdi
    mov [rbp - DFS_STATE], rsi
    mov [rbp - DFS_TZ], rdx
    mov [rbp - DFS_PARTS], rcx
    test rdx, rdx
    jz .naive
    IS_NONE rdx
    je .naive
    mov rdi, rdx
    lea rsi, [rel tzinfo_type]
    call dt_type_is
    test eax, eax
    jnz .make
    SET_EXC exc_TypeError_type, "bad tzinfo state arg"
    RET_NULL
    jmp .out
.naive:
    mov qword [rbp - DFS_TZ], 0
.make:
    mov rdi, [rbp - DFS_TYPE]
    call builtin_sub_alloc
    mov rsi, [rbp - DFS_STATE]
    lea rdi, [rax + PyDt.year]
    mov ecx, DT_BOTH_BYTES
    lea rdx, [rax + PyDt.month]         ; the byte that carries the fold
    mov r8, [rbp - DFS_PARTS]
    cmp r8d, DT_TIME
    ja .copy
    mov ecx, DT_DATE_BYTES
    jne .copy
    lea rdi, [rax + PyDt.hour]
    mov ecx, DT_TIME_BYTES
    lea rdx, [rax + PyDt.hour]
.copy:
    rep movsb
    cmp r8d, DT_DATE
    je .out
    btr word [rdx], 7
    setc [rax + PyDt.fold]
    mov rcx, [rbp - DFS_TZ]
    test rcx, rcx
    jz .out
    INCREF_OBJ rcx, rdx
    mov [rax + PyDt.tzinfo], rcx
.out:
    pop rbx
    leave
    ret
END_FUNC dt_from_state

;; dt_dealloc(rdi = a date, time or datetime) -> nothing
DEF_FUNC dt_dealloc, 8                  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call dt_clear
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC dt_dealloc

;; dt_clear(rdi = a date, time or datetime) -> eax = 0
DEF_FUNC dt_clear
    xor eax, eax
    xchg rax, [rdi + PyDt.tzinfo]
    test rax, rax
    jz .done
    mov rdi, rax
    call obj_decref
.done:
    xor eax, eax
    leave
    ret
END_FUNC dt_clear

;; dt_traverse(rdi = a date, time or datetime, r14 = visit) -> eax = 0
;; Only an instance of a subclass is tracked.
DEF_FUNC dt_traverse, 8                 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyDt.tzinfo]
    VISIT_V rdi, rax
    mov rdi, rbx
    mov esi, PyDt_size
    call gc_visit_subclass
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC dt_traverse

;; dt_compared(edi = what comparing gave, signed, esi = PY_LT..PY_GE)
;;   -> rax = True or False
;; ABI: leaf
DEF_FUNC_BARE dt_compared
    mov eax, 1 << PY_LT | 1 << PY_LE | 1 << PY_NE
    mov ecx, 1 << PY_LE | 1 << PY_EQ | 1 << PY_GE
    mov edx, 1 << PY_GT | 1 << PY_GE | 1 << PY_NE
    test edi, edi
    cmovz eax, ecx
    cmovg eax, edx
    bt eax, esi
    lea rax, [rel bool_false]
    lea rcx, [rel bool_true]
    cmovc rax, rcx
    ret
END_FUNC dt_compared

;; dt_memcmp(rdi, rsi = bytes, edx = how many) -> edi = below, at or above 0
;; ABI: leaf
DEF_FUNC_BARE dt_memcmp
    xor ecx, ecx
.next:
    movzx eax, byte [rdi + rcx]
    movzx r8d, byte [rsi + rcx]
    sub eax, r8d
    jnz .done
    inc ecx
    cmp ecx, edx
    jb .next
.done:
    mov edi, eax
    ret
END_FUNC dt_memcmp

;; dt_total_us(rdi = a time or datetime) -> rax = its microseconds since
;;   ordinal 0, or since midnight
DEF_FUNC dt_total_us, 8                 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    xor eax, eax
    movzx edi, word [rbx + PyDt.year]
    test edi, edi
    jz .days
    rol di, 8
    movzx esi, byte [rbx + PyDt.month]
    movzx edx, byte [rbx + PyDt.day]
    call dt_ymd_to_ord
.days:
    imul rax, rax, 24
    movzx ecx, byte [rbx + PyDt.hour]
    add rax, rcx
    imul rax, rax, 60
    movzx ecx, byte [rbx + PyDt.minute]
    add rax, rcx
    imul rax, rax, 60
    movzx ecx, byte [rbx + PyDt.second]
    add rax, rcx
    imul rax, rax, 1000000
    mov ecx, [rbx + PyDt.microsecond - 1]
    bswap ecx
    and ecx, 0xFFFFFF
    add rax, rcx
    pop rbx
    leave
    ret
END_FUNC dt_total_us

;; dt_delta_us(rdi = a timedelta within a day) -> rax = it in microseconds
;; ABI: leaf
DEF_FUNC_BARE dt_delta_us
    imul rax, [rdi + PyDelta.days], DT_DAY_SECONDS
    add rax, [rdi + PyDelta.seconds]
    imul rax, rax, 1000000
    add rax, [rdi + PyDelta.microseconds]
    ret
END_FUNC dt_delta_us

;; dt_offset(rdi = a time or datetime) -> rax = what its tzinfo's utcoffset()
;;   says of it, a timedelta or None, owned
;; Fails: 0
DEF_FUNC_BARE dt_offset
    LOAD_NONE rdx
    cmp word [rdi + PyDt.year], 0
    cmovne rdx, rdi             ; a time is not told which time is asked about
    mov rdi, [rdi + PyDt.tzinfo]
    mov esi, DTN_utcoffset
    jmp dt_tz_ask
END_FUNC dt_offset

;; dt_refold(rdi = a time or datetime, esi = the half, edx = a fold) -> rax =
;;   the same with that fold, in the same type with no constructor called
;; Fails: 0
DRF_TYPE  equ 8
DRF_PARTS equ 16
DRF_F     equ 96
DRF_FRAME equ 96                ; + 0 pushes = 96, 16-aligned
DEF_FUNC_LOCAL dt_refold, DRF_FRAME
    mov rax, [rdi + PyObject.ob_type]
    mov [rbp - DRF_TYPE], rax
    mov [rbp - DRF_PARTS], rsi
    lea rsi, [rbp - DRF_F]
    call dt_load
    mov [rbp - DRF_F + DtF.fold], rdx
    mov rdi, [rbp - DRF_TYPE]
    lea rsi, [rbp - DRF_F]
    mov edx, [rbp - DRF_PARTS]
    call dt_make                ; err: 0 is the answer then
    leave
    ret
END_FUNC dt_refold

;; dt_hash(rdi = a time or datetime) -> rax = its hash
;; Fails: -1
;; Two that are equal in different zones hash alike, so an aware one is hashed
;; as how far it is from the start of time in UTC.
DHA_FRAME equ 8                 ; + 3 pushes = 32, 16-aligned
DEF_FUNC dt_hash, DHA_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov rax, [rbx + PyDt.hash]
    test rax, rax
    jnz .out
    cmp byte [rbx + PyDt.fold], 0
    je .first
    mov esi, DT_TIME
    mov eax, DT_BOTH
    cmp word [rbx + PyDt.year], 0
    cmovne esi, eax
    xor edx, edx
    call dt_refold
    ERR_NULL .fail
    mov r12, rax
    mov rdi, rax
    call dt_offset              ; err: looked at once the copy is released
    mov rdi, r12
    mov r12, rax
    call obj_decref
    mov rax, r12
    jmp .asked
.first:
    call dt_offset              ; err: looked at just below
.asked:
    ERR_NULL .fail
    IS_NONE rax
    je .naive
    mov r12, rax
    mov rdi, rax
    call dt_delta_us
    mov r13, rax
    mov rdi, r12
    call obj_decref
    mov rdi, rbx
    call dt_total_us
    sub rax, r13
    lea rdi, [rel timedelta_type]
    xor esi, esi
    xor edx, edx
    mov rcx, rax
    call delta_make
    ERR_NULL .fail
    mov r12, rax
    mov rdi, rax
    call obj_hash               ; err: a timedelta has a hash
    mov r13, rax
    mov rdi, r12
    call obj_decref
    mov rax, r13
    jmp .keep
.naive:
    lea rdi, [rbx + PyDt.year]
    mov esi, DT_BOTH_BYTES
    cmp word [rdi], 0
    jne .bytes
    lea rdi, [rbx + PyDt.hour]
    mov esi, DT_TIME_BYTES
.bytes:
    call bytes_hash_raw
.keep:
    mov [rbx + PyDt.hash], rax
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fail:
    mov rax, -1
    jmp .out
END_FUNC dt_hash

;; dt_fold_matters(rdi = a datetime, rsi = its offset) -> rax = 1 if the offset
;;   is another with the fold the other way, else 0
;; Fails: -1
DFM_OFF   equ 8
DFM_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL dt_fold_matters, DFM_FRAME
    push rbx
    mov [rbp - DFM_OFF], rsi
    movzx edx, byte [rdi + PyDt.fold]
    xor edx, 1
    mov esi, DT_BOTH
    call dt_refold
    ERR_NULL .fail
    mov rbx, rax
    mov rdi, rax
    call dt_offset              ; err: looked at once the copy is released
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    test rbx, rbx
    jz .fail
    xor eax, eax
    mov rcx, [rbp - DFM_OFF]
    cmp rbx, rcx
    je .told
    mov eax, 1
    IS_NONE rbx
    je .told
    IS_NONE rcx
    je .told
    mov rdx, [rbx + PyDelta.days]
    xor rdx, [rcx + PyDelta.days]
    mov rsi, [rbx + PyDelta.seconds]
    xor rsi, [rcx + PyDelta.seconds]
    or rdx, rsi
    mov rsi, [rbx + PyDelta.microseconds]
    xor rsi, [rcx + PyDelta.microseconds]
    xor eax, eax
    or rdx, rsi
    setnz al
.told:
    mov [rbp - DFM_OFF], rax
    mov rdi, rbx
    call obj_decref
    mov rax, [rbp - DFM_OFF]
.out:
    pop rbx
    leave
    ret
.fail:
    mov rax, -1
    jmp .out
END_FUNC dt_fold_matters

;; dt_compare(rdi, rsi = two times or two datetimes, edx = PY_*) -> rax = bool
;; Fails: 0
DCP_OP    equ 8
DCP_OFF1  equ 16                ; owned, or 0
DCP_OFF2  equ 24                ; owned, or 0
DCP_DIFF  equ 32
DCP_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
DEF_FUNC dt_compare, DCP_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov [rbp - DCP_OP], rdx
    xor eax, eax
    mov [rbp - DCP_OFF1], rax
    mov [rbp - DCP_OFF2], rax
    mov rax, [rdi + PyDt.tzinfo]
    cmp rax, [rsi + PyDt.tzinfo]
    jne .zones
    call .bytes
.told:
    mov esi, [rbp - DCP_OP]
    call dt_compared
.out:
    mov rbx, rax
    mov rdi, [rbp - DCP_OFF1]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - DCP_OFF2]
    XDECREF_V rdi, rcx
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
;; .bytes() -> edi = how the two compare as they stand
.bytes:
    lea rdi, [rbx + PyDt.year]
    lea rsi, [r12 + PyDt.year]
    mov edx, DT_BOTH_BYTES
    jmp dt_memcmp

.zones:
    call dt_offset
    ERR_NULL .out
    mov [rbp - DCP_OFF1], rax
    mov rdi, r12
    call dt_offset
    ERR_NULL .out
    mov [rbp - DCP_OFF2], rax
    mov rdi, [rbp - DCP_OFF1]
    cmp rax, rdi
    je .alike
    IS_NONE rax
    je .mixed
    IS_NONE rdi
    je .mixed
    mov rsi, rax
    mov rcx, [rdi + PyDelta.days]
    cmp rcx, [rsi + PyDelta.days]
    jne .apart
    mov rcx, [rdi + PyDelta.seconds]
    cmp rcx, [rsi + PyDelta.seconds]
    jne .apart
    mov rcx, [rdi + PyDelta.microseconds]
    cmp rcx, [rsi + PyDelta.microseconds]
    jne .apart
.alike:
    call .bytes
    jmp .folds
.apart:
    ; Both in UTC.  A time leaves the microseconds of an offset out.
    call dt_delta_us
    mov [rbp - DCP_DIFF], rax
    mov rdi, [rbp - DCP_OFF2]
    call dt_delta_us
    sub [rbp - DCP_DIFF], rax
    cmp word [rbx + PyDt.year], 0
    jne .whole_offsets
    mov rdi, [rbp - DCP_OFF1]
    mov rax, [rdi + PyDelta.microseconds]
    mov rdi, [rbp - DCP_OFF2]
    sub rax, [rdi + PyDelta.microseconds]
    sub [rbp - DCP_DIFF], rax
.whole_offsets:
    mov rdi, rbx
    call dt_total_us
    sub rax, [rbp - DCP_DIFF]
    mov [rbp - DCP_DIFF], rax
    mov rdi, r12
    call dt_total_us
    mov rcx, [rbp - DCP_DIFF]
    xor edi, edi
    xor edx, edx
    cmp rcx, rax
    setg dil
    setl dl
    sub edi, edx
.folds:
    ; PEP 495: equality between zones is off where a fold decides the offset.
    test edi, edi
    jnz .told
    mov eax, [rbp - DCP_OP]
    cmp eax, PY_EQ
    je .look
    cmp eax, PY_NE
    jne .told
.look:
    cmp word [rbx + PyDt.year], 0
    je .told
    mov rdi, rbx
    mov rsi, [rbp - DCP_OFF1]
    call dt_fold_matters        ; err: rax is negative then
    test rax, rax
    js .fail
    jnz .unequal
    mov rdi, r12
    mov rsi, [rbp - DCP_OFF2]
    call dt_fold_matters        ; err: rax is negative then
    test rax, rax
    js .fail
    jnz .unequal
    xor edi, edi
    jmp .told
.unequal:
    mov edi, 1
    jmp .told
.mixed:
    mov edi, 1
    mov eax, [rbp - DCP_OP]
    cmp eax, PY_EQ
    je .told
    cmp eax, PY_NE
    je .told
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "can't compare offset-naive and offset-aware %ss"
    CSTRING rdx, "time"
    cmp word [rbx + PyDt.year], 0
    je .refuse
    CSTRING rdx, "datetime"
.refuse:
    call exc_format
.fail:
    RET_NULL
    jmp .out
END_FUNC dt_compare

;; ############################################################################
;;                       CALLING OTHER PEOPLE'S OBJECTS
;; ############################################################################

;; dt_call_method(rdi = Value, esi = DTN_*, rdx = arguments, ecx = how many)
;;   -> rax = what it gives, owned
;; Fails: 0
DCM_ARGS  equ 8
DCM_N     equ 16
DCM_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC dt_call_method, DCM_FRAME
    push rbx
    mov [rbp - DCM_ARGS], rdx
    mov [rbp - DCM_N], rcx
    lea rax, [rel dt_names]
    mov rsi, [rax + rsi*8]
    call pk_getattr
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    mov rsi, [rbp - DCM_ARGS]
    mov rdx, [rbp - DCM_N]
    call obj_call_n             ; err: 0 is the answer then
    mov rcx, rax
    mov rdi, rbx
    mov rbx, rcx
    DECREF_V rdi, rcx
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
END_FUNC dt_call_method

;; dt_time_attr(esi = DTN_*) -> rax = that attribute of the time module, owned
;; Fails: 0
DTA_NAME  equ 8
DTA_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL dt_time_attr, DTA_FRAME
    push rbx
    mov [rbp - DTA_NAME], rsi
    mov rdi, [rel dt_names + DTN_time*8]
    xor esi, esi
    xor edx, edx
    call import_module
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    lea rax, [rel dt_names]
    mov rsi, [rbp - DTA_NAME]
    mov rsi, [rax + rsi*8]
    call pk_getattr             ; err: 0 is the answer then
    xchg rbx, rax
    mov rdi, rax
    call obj_decref
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
END_FUNC dt_time_attr

;; dt_time_call(esi = DTN_*, rdx = arguments, ecx = how many) -> rax = what
;;   that function of the time module gives, owned
;; Fails: 0
DTC_ARGS  equ 8
DTC_N     equ 16
DTC_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC dt_time_call, DTC_FRAME
    push rbx
    mov [rbp - DTC_ARGS], rdx
    mov [rbp - DTC_N], rcx
    call dt_time_attr
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    mov rsi, [rbp - DTC_ARGS]
    mov rdx, [rbp - DTC_N]
    call obj_call_n             ; err: 0 is the answer then
    xchg rbx, rax
    mov rdi, rax
    DECREF_V rdi, rcx
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
END_FUNC dt_time_call

;; dt_tz_ask(rdi = a tzinfo, or 0 or None, esi = DTN_utcoffset or DTN_dst,
;;           rdx = the argument) -> rax = a timedelta within a day, or None
;; Fails: 0
DTZ_NAME  equ 8
DTZ_ARG   equ 16
DTZ_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC dt_tz_ask, DTZ_FRAME
    push rbx
    test rdi, rdi
    jz .none
    IS_NONE rdi
    je .none
    cmp esi, DTN_utcoffset
    jne .ask
    IS_OBJ_TYPE rdi, timezone_type
    jne .ask
    mov rax, [rdi + PyTimeZone.offset]
    INCREF_OBJ rax, rcx
    jmp .out
.ask:
    mov [rbp - DTZ_NAME], rsi
    mov [rbp - DTZ_ARG], rdx
    lea rdx, [rbp - DTZ_ARG]
    mov ecx, 1
    call dt_call_method
    ERR_NULL .out
    IS_NONE rax
    je .out
    mov rbx, rax
    mov rdi, rax
    lea rsi, [rel timedelta_type]
    call dt_type_is
    test eax, eax
    jz .bad_type
    mov rdi, rbx
    call dt_within_day
    test eax, eax
    jz .bad_value
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
.none:
    LOAD_NONE rax
    jmp .out
.bad_type:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "tzinfo.%S() must return None or timedelta, not '%T'"
    lea rax, [rel dt_names]
    mov rdx, [rbp - DTZ_NAME]
    mov rdx, [rax + rdx*8]
    mov rcx, rbx
    call exc_format
    jmp .drop
.bad_value:
    SET_EXC exc_ValueError_type, "offset must be a timedelta strictly between -timedelta(hours=24) and timedelta(hours=24)."
.drop:
    DECREF_V rbx, rcx
    RET_NULL
    jmp .out
END_FUNC dt_tz_ask

;; dt_within_day(rdi = a timedelta) -> eax = 1 if it is strictly between minus
;;   one day and one day, else 0
;; ABI: leaf
DEF_FUNC_BARE dt_within_day
    xor eax, eax
    mov rcx, [rdi + PyDelta.days]
    test rcx, rcx
    jz .yes
    cmp rcx, -1
    jne .no
    mov rcx, [rdi + PyDelta.seconds]
    or rcx, [rdi + PyDelta.microseconds]
    jz .no
.yes:
    mov eax, 1
.no:
    ret
END_FUNC dt_within_day

;; dt_tz_name(rdi = a tzinfo, or 0 or None, rsi = the argument) -> rax = a str
;;   or None
;; Fails: 0
DTM_ARG   equ 8
DTM_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC dt_tz_name, DTM_FRAME
    push rbx
    test rdi, rdi
    jz .none
    IS_NONE rdi
    je .none
    mov [rbp - DTM_ARG], rsi
    mov esi, DTN_tzname
    lea rdx, [rbp - DTM_ARG]
    mov ecx, 1
    call dt_call_method
    ERR_NULL .out
    IS_NONE rax
    je .out
    mov rbx, rax
    mov rdi, rax
    lea rsi, [rel str_type]
    call dt_type_is
    test eax, eax
    mov rax, rbx
    jz .bad
.out:
    pop rbx
    leave
    ret
.none:
    LOAD_NONE rax
    jmp .out
.bad:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "tzinfo.tzname() must return None or a string, not '%T'"
    mov rdx, rbx
    call exc_format
    DECREF_V rbx, rcx
    RET_NULL
    jmp .out
END_FUNC dt_tz_name

;; ############################################################################
;;                       TEXT
;; ############################################################################

;; dt_put2(rdi = where, esi = 0..99) -> rdi = after its two digits
;; ABI: leaf
DEF_FUNC_BARE dt_put2
    imul eax, esi, 205
    shr eax, 11
    imul ecx, eax, 10
    sub esi, ecx
    shl esi, 8
    lea eax, [rsi + rax + '00']
    mov [rdi], ax
    add rdi, 2
    ret
END_FUNC dt_put2

;; dt_put_digits(rdi = where, esi = a number, ecx = how many digits)
;;   -> rdi = after them
;; ABI: leaf
DEF_FUNC_BARE dt_put_digits
    mov eax, esi
    mov r8d, ecx
    mov r9d, 10
.next:
    xor edx, edx
    div r9d
    add edx, '0'
    mov [rdi + r8 - 1], dl
    dec r8d
    jnz .next
    add rdi, rcx
    ret
END_FUNC dt_put_digits

;; dt_put_int(rdi = where, rsi = a number) -> rdi = after it in decimal
;; ABI: leaf
DEF_FUNC_BARE dt_put_int
    mov rax, rsi
    test rax, rax
    jns .positive
    mov byte [rdi], '-'
    inc rdi
    neg rax
.positive:
    mov r8, rax
    mov r9d, 10
    xor ecx, ecx
.count:
    xor edx, edx
    div r9
    inc ecx
    test rax, rax
    jnz .count
    mov rax, r8
    mov r8d, ecx
.next:
    xor edx, edx
    div r9
    add edx, '0'
    mov [rdi + r8 - 1], dl
    dec r8d
    jnz .next
    add rdi, rcx
    ret
END_FUNC dt_put_int

;; dt_put_cstr(rdi = where, rsi = a C string) -> rdi = after it
;; ABI: leaf
DEF_FUNC_BARE dt_put_cstr
    mov al, [rsi]
    test al, al
    jz .done
    mov [rdi], al
    inc rdi
    inc rsi
    jmp dt_put_cstr
.done:
    ret
END_FUNC dt_put_cstr

;; dt_put_date(rdi = where, rsi = a DtF) -> rdi = after YYYY-MM-DD
DEF_FUNC dt_put_date, 8                 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rsi
    mov esi, [rbx + DtF.year]
    mov ecx, 4
    call dt_put_digits
    mov byte [rdi], '-'
    inc rdi
    mov esi, [rbx + DtF.month]
    call dt_put2
    mov byte [rdi], '-'
    inc rdi
    mov esi, [rbx + DtF.day]
    call dt_put2
    pop rbx
    leave
    ret
END_FUNC dt_put_date

;; dt_put_hms(rdi = where, rsi = a DtF, edx = 1, 2 or 3 of its fields)
;;   -> rdi = after HH:MM:SS
DEF_FUNC dt_put_hms
    push rbx
    push r12
    lea rbx, [rsi + DtF.hour]
    mov r12d, edx
.next:
    mov esi, [rbx]
    call dt_put2
    add rbx, 8
    mov byte [rdi], ':'
    inc rdi
    dec r12d
    jnz .next
    dec rdi
    pop r12
    pop rbx
    leave
    ret
END_FUNC dt_put_hms

;; dt_put_time(rdi = where, rsi = a DtF, edx = DT_SPEC_*) -> rdi = after it
DT_SPEC_AUTO   equ 0            ; in the order of dt_timespecs
DT_SPEC_HOURS  equ 1
DT_SPEC_MILLI  equ 4
DT_SPEC_MICRO  equ 5
DPT_FRAME equ 0                 ; + 2 pushes = 16, 16-aligned
DEF_FUNC dt_put_time, DPT_FRAME
    push rbx
    push r12
    mov rbx, rsi
    mov r12d, edx
    test edx, edx
    jnz .fixed
    mov r12d, 3
    cmp qword [rbx + DtF.us], 0
    je .fixed
    mov r12d, DT_SPEC_MICRO
.fixed:
    mov edx, 3
    cmp r12d, 3
    cmovb edx, r12d
    mov rsi, rbx
    call dt_put_hms
    cmp r12d, DT_SPEC_MILLI
    jb .done
    mov byte [rdi], '.'
    inc rdi
    mov eax, [rbx + DtF.us]
    mov ecx, 6
    cmp r12d, DT_SPEC_MILLI
    ja .digits
    xor edx, edx
    mov ecx, 1000
    div ecx
    mov ecx, 3
.digits:
    mov esi, eax
    call dt_put_digits
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC dt_put_time

;; dt_timespec(rdi = a str, or 0) -> eax = DT_SPEC_*
;; Fails: -1
DEF_FUNC dt_timespec
    push rbx
    push r12
    xor ebx, ebx
    test rdi, rdi
    jz .found
    lea r12, [rdi + PyStrObject.data]
    mov rcx, [rdi + PyStrObject.ob_size]
    test rcx, rcx
    jz .next
    mov rdi, r12
    xor eax, eax
    repne scasb                 ; rcx = 0 and ZF clear if there is none
    je .null
.next:
    lea rax, [rel dt_timespecs]
    mov rsi, [rax + rbx*8]
    mov rdi, r12
    call ap_strcmp
    test eax, eax
    jz .found
    inc ebx
    cmp ebx, DT_SPEC_MICRO
    jbe .next
    SET_EXC exc_ValueError_type, "Unknown timespec value"
    jmp .fail
.null:
    SET_EXC exc_ValueError_type, "embedded null character"
.fail:
    mov rbx, -1
.found:
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC dt_timespec

;; dt_put_offset(rdi = where, esi = a separator or 0, rdx = a tzinfo or 0 or
;;               None, rcx = utcoffset()'s argument) -> rax = after +HH:MM and
;;   as much more as it takes, or where it was if there is no offset
;; Fails: 0
DPO_WHERE equ 8
DPO_SEP   equ 16
DPO_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC dt_put_offset, DPO_FRAME
    push rbx
    push r12
    mov [rbp - DPO_WHERE], rdi
    mov [rbp - DPO_SEP], rsi
    mov rdi, rdx
    mov esi, DTN_utcoffset
    mov rdx, rcx
    call dt_tz_ask
    ERR_NULL .out
    IS_NONE rax
    je .where
    mov rbx, rax
    mov rdi, rax
    mov rsi, [rbp - DPO_WHERE]
    mov rdx, [rbp - DPO_SEP]
    call dt_put_delta
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rax, rbx
.out:
    pop r12
    pop rbx
    leave
    ret
.where:
    mov rax, [rbp - DPO_WHERE]
    jmp .out
END_FUNC dt_put_offset

;; dt_put_delta(rdi = a timedelta within a day, rsi = where, edx = a separator
;;              or 0) -> rax = after it as a signed offset
DPD_FRAME equ 8                 ; + 3 pushes = 32, 16-aligned
DEF_FUNC dt_put_delta, DPD_FRAME
    push rbx
    push r12
    push r13
    mov r13d, edx
    mov rbx, [rdi + PyDelta.seconds]
    mov r12, [rdi + PyDelta.microseconds]
    mov eax, '+'
    cmp qword [rdi + PyDelta.days], 0
    jge .positive
    ; -1 day and so much: what is left of the day, the other way.
    mov eax, '-'
    neg rbx
    add rbx, DT_DAY_SECONDS
    test r12, r12
    jz .positive
    dec rbx
    neg r12
    add r12, 1000000
.positive:
    mov rdi, rsi
    mov [rdi], al
    inc rdi
    mov eax, ebx
    xor edx, edx
    mov ecx, 3600
    div ecx
    mov ebx, edx
    mov esi, eax
    call dt_put2
    call .separate
    mov eax, ebx
    xor edx, edx
    mov ecx, 60
    div ecx
    mov ebx, edx
    mov esi, eax
    call dt_put2
    mov eax, ebx
    or eax, r12d
    jz .done
    call .separate
    mov esi, ebx
    call dt_put2
    test r12d, r12d
    jz .done
    mov byte [rdi], '.'
    inc rdi
    mov esi, r12d
    mov ecx, 6
    call dt_put_digits
.done:
    mov rax, rdi
    pop r13
    pop r12
    pop rbx
    leave
    ret
.separate:
    test r13d, r13d
    jz .separated
    mov [rdi], r13b
    inc rdi
.separated:
    ret
END_FUNC dt_put_delta

;; dt_repr_end(rdi = a repr without its closing parenthesis, taken, rsi = a
;;             tzinfo or 0, rdx = the fold, ecx = 1 to put the fold first)
;;   -> rax = the whole repr
;; Fails: 0
DRE_HEAD  equ 24                ; the arguments of the format
DRE_OWN   equ 32
DRE_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC dt_repr_end, DRE_FRAME
    push rbx
    mov [rbp - DRE_HEAD], rdi
    mov [rbp - DRE_OWN], rdi
    mov [rbp - DRE_HEAD + 8], rsi
    mov [rbp - DRE_HEAD + 16], rdx
    test rsi, rsi
    jnz .aware
    mov [rbp - DRE_HEAD + 8], rdx
    CSTRING rdi, "%S)"
    test rdx, rdx
    jz .format
    CSTRING rdi, "%S, fold=%d)"
    jmp .format
.aware:
    CSTRING rdi, "%S, tzinfo=%R)"
    test rdx, rdx
    jz .format
    CSTRING rdi, "%S, tzinfo=%R, fold=%d)"
    test ecx, ecx
    jz .format
    CSTRING rdi, "%S, fold=%d, tzinfo=%R)"
    mov [rbp - DRE_HEAD + 8], rdx
    mov [rbp - DRE_HEAD + 16], rsi
.format:
    lea rsi, [rbp - DRE_HEAD]
    call str_vformat            ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, [rbp - DRE_OWN]
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC dt_repr_end

;; dt_strftime(rdi = the date, time or datetime, rsi = the format, a str, rdx =
;;             a time tuple, rcx = what its tzinfo is asked about) -> rax = str
;; Fails: 0
;; time.strftime() does the work once %z, %:z, %Z and %f are filled in.
DSF_OBJ   equ 8
DSF_FMT   equ 16
DSF_TUPLE equ 24
DSF_ARG   equ 32
DSF_OUT   equ 40                ; the new format so far, owned, or 0
DSF_CACHE equ 72                ; the four replacements, owned, or 0
DSF_CALL  equ 88                ; two arguments
DSF_BUF   equ 136               ; 48 bytes for an offset or a fraction
DSF_FRAME equ 136               ; + 5 pushes = 176, 16-aligned
DEF_FUNC dt_strftime, DSF_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov [rbp - DSF_OBJ], rdi
    mov [rbp - DSF_FMT], rsi
    mov [rbp - DSF_TUPLE], rdx
    mov [rbp - DSF_ARG], rcx
    xor eax, eax
    mov [rbp - DSF_OUT], rax
    mov [rbp - DSF_CACHE], rax
    mov [rbp - DSF_CACHE + 8], rax
    mov [rbp - DSF_CACHE + 16], rax
    mov [rbp - DSF_CACHE + 24], rax
    lea r12, [rsi + PyStrObject.data]   ; r12 = what has not been copied
    mov r13, r12                        ; r13 = where the scan is
    mov r14, [rsi + PyStrObject.ob_size]
    add r14, r12                        ; r14 = the end
.scan:
    cmp r13, r14
    jae .scanned
    cmp byte [r13], '%'
    je .percent
    inc r13
    jmp .scan
.percent:
    lea rax, [r13 + 1]
    cmp rax, r14
    jae .scanned
    movzx ecx, byte [rax]
    inc rax                     ; rax = after the code
    xor r15d, r15d              ; r15 = which replacement
    cmp cl, 'z'
    je .code
    inc r15d
    cmp cl, ':'
    je .colon
    inc r15d
    cmp cl, 'Z'
    je .code
    inc r15d
    cmp cl, 'f'
    je .code
.not_ours:
    mov r13, rax
    jmp .scan
.colon:
    cmp rax, r14
    jae .not_ours
    cmp byte [rax], 'z'
    jne .not_ours
    inc rax
.code:
    mov rbx, rax
    mov rdi, r12
    mov rsi, r13
    sub rsi, rdi
    call str_new
    mov rdi, rax
    call .append
    ERR_NULL .fail
    mov r12, rbx
    mov r13, rbx
    mov rax, [rbp - DSF_CACHE + r15*8]
    test rax, rax
    jnz .known
    call .replacement
    ERR_NULL .fail
    mov [rbp - DSF_CACHE + r15*8], rax
.known:
    INCREF_V rax, rcx
    mov rdi, rax
    call .append
    ERR_NULL .fail
    jmp .scan

.scanned:
    cmp qword [rbp - DSF_OUT], 0
    je .as_given
    mov rdi, r12
    mov rsi, r14
    sub rsi, rdi
    call str_new
    mov rdi, rax
    call .append
    ERR_NULL .fail
    jmp .call
.as_given:
    mov rax, [rbp - DSF_FMT]
    INCREF_OBJ rax, rcx
    mov [rbp - DSF_OUT], rax
.call:
    mov rax, [rbp - DSF_OUT]
    mov [rbp - DSF_CALL], rax
    mov rax, [rbp - DSF_TUPLE]
    mov [rbp - DSF_CALL + 8], rax
    mov esi, DTN_strftime
    lea rdx, [rbp - DSF_CALL]
    mov ecx, 2
    call dt_time_call           ; err: 0 is the answer then
    mov rbx, rax
.release:
    xor r12d, r12d
.drop:
    mov rdi, [rbp - DSF_CACHE + r12*8]
    XDECREF_V rdi, rcx
    inc r12d
    cmp r12d, 5                 ; and DSF_OUT, which follows them
    jb .drop
    mov rax, rbx
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor ebx, ebx
    jmp .release

;; .append(rdi = a str, taken) -> rax = 1
;; Fails: 0
.append:
    sub rsp, 8
    mov rsi, rdi
    mov rdi, [rbp - DSF_OUT]
    test rdi, rdi
    jz .first
    mov [rbp - DSF_CALL], rsi
    call str_concat             ; err: 0 is the answer then
    xchg rax, [rbp - DSF_OUT]
    mov rdi, rax
    DECREF_V rdi, rcx
    mov rdi, [rbp - DSF_CALL]
    DECREF_V rdi, rcx
    mov rax, [rbp - DSF_OUT]
    add rsp, 8
    ret
.first:
    mov [rbp - DSF_OUT], rsi
    mov eax, 1
    add rsp, 8
    ret

;; .replacement(r15 = which) -> rax = a str, owned
;; Fails: 0
.replacement:
    sub rsp, 8
    mov rdi, [rbp - DSF_OBJ]
    mov rdx, [rdi + PyDt.tzinfo]
    cmp r15d, 2
    je .zone_name
    ja .fraction
    xor esi, esi
    mov eax, ':'
    test r15d, r15d
    cmovnz esi, eax
    lea rdi, [rbp - DSF_BUF]
    mov rcx, [rbp - DSF_ARG]
    call dt_put_offset
    ERR_NULL .replaced
.text:
    lea rdi, [rbp - DSF_BUF]
    mov rsi, rax
    sub rsi, rdi
    call str_new
.replaced:
    add rsp, 8
    ret
.fraction:
    mov esi, [rdi + PyDt.microsecond - 1]
    bswap esi
    and esi, 0xFFFFFF
    lea rdi, [rbp - DSF_BUF]
    mov ecx, 6
    call dt_put_digits
    mov rax, rdi
    jmp .text
.zone_name:
    mov rdi, rdx
    mov rsi, [rbp - DSF_ARG]
    call dt_tz_name
    ERR_NULL .replaced
    IS_NONE rax
    lea rcx, [rbp - DSF_BUF]
    cmove rax, rcx
    je .text
    ; A percent sign in the name must not be read as a code.
    mov [rbp - DSF_BUF], rax
    mov rdi, rax
    mov rax, [rel dt_percent]
    mov [rbp - DSF_CALL], rax
    mov rax, [rel dt_percent + 8]
    mov [rbp - DSF_CALL + 8], rax
    mov esi, DTN_replace
    lea rdx, [rbp - DSF_CALL]
    mov ecx, 2
    call dt_call_method         ; err: 0 is the answer then
    mov rdi, [rbp - DSF_BUF]
    mov [rbp - DSF_BUF], rax
    DECREF_V rdi, rcx
    mov rdi, [rbp - DSF_BUF]
    test rdi, rdi
    jz .no_name
    lea rsi, [rel str_type]
    call dt_type_is
    test eax, eax
    mov rax, [rbp - DSF_BUF]
    jnz .replaced
    mov rdi, rax
    DECREF_V rdi, rcx
    SET_EXC exc_TypeError_type, "tzname.replace() did not return a string"
.no_name:
    RET_NULL
    jmp .replaced
END_FUNC dt_strftime

;; dt_struct_time(rdi = a DtF, esi = the DST flag) -> rax = time.struct_time()
;;   of it, owned
;; Fails: 0
DST_DST   equ 8
DST_TUPLE equ 16
DST_WDAY  equ 24
DST_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC dt_struct_time, DST_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - DST_DST], rsi
    mov edi, [rbx + DtF.year]
    mov esi, [rbx + DtF.month]
    mov edx, [rbx + DtF.day]
    call dt_weekday
    mov [rbp - DST_WDAY], rax
    mov edi, 9
    call tuple_new
    mov [rbp - DST_TUPLE], rax
    mov r10, [rax + PyTupleObject.ob_item]
    xor ecx, ecx
.field:
    DT_INT rax, [rbx + rcx*8]
    mov [r10 + rcx*8], rax
    inc ecx
    cmp ecx, 6
    jb .field
    DT_INT rax, [rbp - DST_WDAY]
    mov [r10 + 6*8], rax
    movsxd rcx, dword [rbp - DST_DST]
    DT_INT rax, rcx
    mov [r10 + 8*8], rax
    mov edi, [rbx + DtF.year]
    call dt_is_leap
    mov esi, [rbx + DtF.month]
    lea rcx, [rel dt_days_before]
    movzx edx, word [rcx + rsi*2]
    add edx, [rbx + DtF.day]
    cmp esi, 3
    jb .counted
    add edx, eax
.counted:
    DT_INT rax, rdx
    mov [r10 + 7*8], rax
    mov esi, DTN_struct_time
    lea rdx, [rbp - DST_TUPLE]
    mov ecx, 1
    call dt_time_call           ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, [rbp - DST_TUPLE]
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC dt_struct_time

;; ############################################################################
;;                       READING ISO 8601
;; ############################################################################

;; dt_digits(rsi = text, ecx = how many digits) -> rsi = after them, eax = the
;;   number, or -1
;; ABI: leaf
DEF_FUNC_BARE_LOCAL dt_digits
    xor eax, eax
    test ecx, ecx
    jz .done
.next:
    movzx edx, byte [rsi]
    sub edx, '0'
    cmp edx, 9
    ja .bad
    lea eax, [rax + rax*4]
    lea eax, [rdx + rax*2]
    inc rsi
    dec ecx
    jnz .next
.done:
    ret
.bad:
    mov eax, -1
    ret
END_FUNC dt_digits

;; dt_parse_date(rdi = text ending in a zero byte, rsi = its bytes, rdx = a
;;               DtF) -> eax = 0, or below 0 for anything else
DPA_END   equ 8
DPA_DASH  equ 16
DPA_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC dt_parse_date, DPA_FRAME
    push rbx
    mov rbx, rdx
    add rsi, rdi
    mov [rbp - DPA_END], rsi
    mov rsi, rdi
    mov ecx, 4
    call dt_digits
    test eax, eax
    js .out
    mov [rbx + DtF.year], rax
    xor eax, eax
    cmp byte [rsi], '-'
    sete al
    mov [rbp - DPA_DASH], rax
    add rsi, rax
    cmp byte [rsi], 'W'
    je .week
    mov ecx, 2
    call dt_digits
    test eax, eax
    js .out
    mov [rbx + DtF.month], rax
    cmp qword [rbp - DPA_DASH], 0
    je .day
    cmp byte [rsi], '-'
    jne .bad
    inc rsi
.day:
    mov ecx, 2
    call dt_digits
    test eax, eax
    js .out
    mov [rbx + DtF.day], rax
    xor eax, eax
.out:
    pop rbx
    leave
    ret
.bad:
    mov eax, -1
    jmp .out
.week:
    inc rsi
    mov ecx, 2
    call dt_digits
    test eax, eax
    js .out
    mov [rbx + DtF.month], rax
    mov eax, 1
    cmp rsi, [rbp - DPA_END]
    jae .week_day
    cmp qword [rbp - DPA_DASH], 0
    je .one_digit
    cmp byte [rsi], '-'
    jne .bad
    inc rsi
.one_digit:
    mov ecx, 1
    call dt_digits
    test eax, eax
    js .out
.week_day:
    mov [rbx + DtF.day], rax
    mov rdi, rbx
    pop rbx
    leave
    jmp dt_iso_to_ymd
END_FUNC dt_parse_date

;; dt_parse_clock(rdi = text ending in a zero byte, rsi = where the clock ends,
;;                rdx = where hour, minute, second and microsecond go) -> eax =
;;   0, or 1 if more text follows, or below 0 if it is no clock
DPC_FRAME equ 0                 ; + 4 pushes = 32, 16-aligned
DEF_FUNC_LOCAL dt_parse_clock, DPC_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdx
    mov r12, rsi                ; r12 = the end
    xor eax, eax
    mov [rbx], rax
    mov [rbx + 8], rax
    mov [rbx + 16], rax
    mov [rbx + 24], rax
    mov rsi, rdi
    xor r13d, r13d              ; r13 = which field
    mov r14d, 1                 ; r14 = whether a colon separates them
.field:
    mov ecx, 2
    call dt_digits
    test eax, eax
    js .out
    mov [rbx + r13*8], rax
    movzx eax, byte [rsi]       ; eax = what follows it
    inc rsi
    test r13d, r13d
    jnz .not_first
    xor r14d, r14d
    cmp al, ':'
    sete r14b
.not_first:
    cmp rsi, r12
    jae .ends
    test r14d, r14d
    jz .no_colon
    cmp al, ':'
    je .next
.no_colon:
    cmp al, '.'
    je .fraction
    cmp al, ','
    je .fraction
    test r14d, r14d
    jnz .bad
    dec rsi
.next:
    inc r13d
    cmp r13d, 3
    jb .field
.fraction:
    mov rcx, r12
    sub rcx, rsi
    mov eax, 6
    cmp rcx, 6
    cmova rcx, rax
    mov r13d, ecx
    call dt_digits
    test eax, eax
    js .out
.scale:
    cmp r13d, 6
    jae .scaled
    lea eax, [rax + rax*4]
    add eax, eax
    inc r13d
    jmp .scale
.scaled:
    mov [rbx + 24], rax
.truncated:
    movzx eax, byte [rsi]
    inc rsi
    lea ecx, [rax - '0']
    cmp ecx, 9
    jbe .truncated
.ends:
    test eax, eax
    setnz al
    movzx eax, al
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.bad:
    mov eax, -4
    jmp .out
END_FUNC dt_parse_clock

;; dt_parse_time(rdi = text ending in a zero byte, rsi = its bytes, rdx = a
;;               DtF) -> rax = 1 with .tz set, owned, or 0 for no ISO time
;; Fails: -1
DPM_F     equ 8
DPM_END   equ 16
DPM_ZONE  equ 48                ; hours, minutes, seconds, microseconds
DPM_FRAME equ 56                ; + 1 push = 64, 16-aligned
DEF_FUNC dt_parse_time, DPM_FRAME
    push rbx
    mov [rbp - DPM_F], rdx
    add rsi, rdi
    mov [rbp - DPM_END], rsi
    mov rbx, rdi                ; rbx = where the zone starts
.find:
    movzx eax, byte [rbx]
    cmp al, 'Z'
    je .found
    cmp al, '+'
    je .found
    cmp al, '-'
    je .found
    inc rbx
    cmp rbx, rsi
    jb .find
.found:
    mov rsi, rbx
    lea rdx, [rdx + DtF.hour]
    call dt_parse_clock
    test eax, eax
    js .no
    cmp rbx, [rbp - DPM_END]
    je .naive
    cmp byte [rbx], 'Z'
    jne .offset
    cmp byte [rbx + 1], 0
    jne .no
.utc:
    mov rax, [rel timezone_utc]
    jmp .have
.naive:
    test eax, eax
    jnz .no
    LOAD_NONE rax
.have:
    INCREF_OBJ rax, rcx
.store:
    mov rcx, [rbp - DPM_F]
    mov [rcx + DtF.tz], rax
    mov eax, 1
.out:
    pop rbx
    leave
    ret
.no:
    xor eax, eax
    jmp .out
.offset:
    lea rdi, [rbx + 1]
    mov rsi, [rbp - DPM_END]
    lea rdx, [rbp - DPM_ZONE]
    call dt_parse_clock
    test eax, eax
    jnz .no
    imul eax, [rbp - DPM_ZONE], 60
    add eax, [rbp - DPM_ZONE + 8]
    imul eax, eax, 60
    add eax, [rbp - DPM_ZONE + 16]
    jz .utc                     ; whatever the microseconds say
    mov ecx, [rbp - DPM_ZONE + 24]
    cmp byte [rbx], '-'
    jne .signed
    neg rax
    neg rcx
.signed:
    lea rdi, [rel timedelta_type]
    xor esi, esi
    mov rdx, rax
    call delta_make
    ERR_NULL .fail
    mov rbx, rax
    mov rdi, rax
    xor esi, esi
    call timezone_new_checked   ; err: looked at once the delta is released
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rax, rbx
    test rax, rax
    jnz .store
.fail:
    mov rax, -1
    jmp .out
END_FUNC dt_parse_time

;; ############################################################################
;;                       TIMESTAMPS
;; ############################################################################

;; dt_timestamp(rdi = Value, esi = 1 to round down to a second, 0 to round to
;;              the nearest even microsecond) -> rax = seconds, rcx =
;;   microseconds, rdx = 0
;; Fails: rdx = -1
DTS_FLOOR equ 8
DTS_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC dt_timestamp, DTS_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - DTS_FLOOR], rsi
    V_IS_FLOAT rdi, rax
    jb .float
    lea rsi, [rel float_type]
    call dt_type_is
    test eax, eax
    jnz .float
    mov rdi, rbx
    call obj_as_index           ; err: -1 is looked into at .maybe
    cmp rax, -1
    je .maybe
.whole:
    xor ecx, ecx
    xor edx, edx
.out:
    pop rbx
    leave
    ret
.maybe:
    mov rcx, [gs:ThreadState.current_exception]
    test rcx, rcx
    jz .whole
    mov rcx, [rcx + PyObject.ob_type]
    CMP_SYM rcx, exc_OverflowError_type
    je .range
    jmp .fail
.float:
    mov rdi, rbx
    call float_to_f64
    ucomisd xmm0, xmm0
    jp .nan
    xor ebx, ebx
    cmp qword [rbp - DTS_FLOOR], 0
    jne .round_down
    roundsd xmm1, xmm0, 3       ; toward zero
    subsd xmm0, xmm1
    mulsd xmm0, [rel dt_f_million]
    roundsd xmm0, xmm0, 0       ; to the nearest even
    cvttsd2si rbx, xmm0         ; an infinity is refused below
    movapd xmm0, xmm1
    jmp .whole_part
.round_down:
    roundsd xmm0, xmm0, 1
.whole_part:
    ucomisd xmm0, [rel dt_f_min]
    jb .range
    ucomisd xmm0, [rel dt_f_max]
    jae .range
    cvttsd2si rax, xmm0
    cmp rbx, 1000000
    jl .below
    sub rbx, 1000000
    inc rax
.below:
    test rbx, rbx
    jns .split
    add rbx, 1000000
    dec rax
.split:
    mov rcx, rbx
    xor edx, edx
    jmp .out
.nan:
    FAIL exc_ValueError_type, "Invalid value NaN (not a number)", .fail
.range:
    SET_EXC exc_OverflowError_type, "timestamp out of range for platform time_t"
.fail:
    mov rdx, -1
    jmp .out
END_FUNC dt_timestamp

TM_SEC    equ 0
TM_MIN    equ 4
TM_HOUR   equ 8
TM_MDAY   equ 12
TM_MON    equ 16
TM_YEAR   equ 20
TM_GMTOFF equ 40
TM_ZONE   equ 48
TM_SIZE   equ 56

;; dt_broken_down(rdi = seconds since the epoch, esi = 1 for local time, 0 for
;;                UTC, rdx = a DtF) -> rax = 0 with its date and time set, and
;;   for local time rcx = the offset in seconds and rdx = the zone's name
;; Fails: -1
DBD_SECS  equ 8
DBD_TM    equ 72
DBD_FRAME equ 72                ; + 1 push = 80, 16-aligned
DEF_FUNC dt_broken_down, DBD_FRAME
    push rbx
    mov rbx, rdx
    mov [rbp - DBD_SECS], rdi
    lea rdi, [rbp - DBD_SECS]
    test esi, esi
    lea rsi, [rbp - DBD_TM]
    jz .utc
    call localtime_r wrt ..plt
    jmp .called
.utc:
    call gmtime_r wrt ..plt
.called:
    test rax, rax
    jz .fail
    movsxd rax, dword [rbp - DBD_TM + TM_YEAR]
    add rax, 1900
    mov [rbx + DtF.year], rax
    mov eax, [rbp - DBD_TM + TM_MON]
    inc eax
    mov [rbx + DtF.month], rax
    mov eax, [rbp - DBD_TM + TM_MDAY]
    mov [rbx + DtF.day], rax
    mov eax, [rbp - DBD_TM + TM_HOUR]
    mov [rbx + DtF.hour], rax
    mov eax, [rbp - DBD_TM + TM_MIN]
    mov [rbx + DtF.minute], rax
    mov eax, [rbp - DBD_TM + TM_SEC]
    mov [rbx + DtF.second], rax
    mov rcx, [rbp - DBD_TM + TM_GMTOFF]
    mov rdx, [rbp - DBD_TM + TM_ZONE]
    xor eax, eax
    pop rbx
    leave
    ret
.fail:
    call __errno_location wrt ..plt
    mov edi, [rax]
    mov ecx, 22                 ; EINVAL, where libc left it at 0
    test edi, edi
    cmovz edi, ecx
    xor esi, esi
    call set_oserror
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC dt_broken_down

;; dt_bad_arg(rdi = the function's name, rsi = which argument, rdx = what it
;;            has to be, rcx = Value) -> rax = -1, with TypeError
DBA_NAME  equ 8
DBA_WHICH equ 16
DBA_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC dt_bad_arg, DBA_FRAME
    push rbx
    mov [rbp - DBA_NAME], rdi
    mov [rbp - DBA_WHICH], rsi
    mov rbx, rdx
    mov rdi, rcx
    call value_type
    mov r9, rax
    mov rdx, [rbp - DBA_NAME]
    mov rcx, [rbp - DBA_WHICH]
    mov r8, rbx
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "%s() argument %d must be %s, not %A"
    call exc_format
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC dt_bad_arg

;; dt_need_str(rdi = the function's name, rsi = which argument, rdx = Value)
;;   -> rax = 0 for a str
;; Fails: -1
DNS_NAME  equ 8
DNS_WHICH equ 16
DNS_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC dt_need_str, DNS_FRAME
    push rbx
    mov [rbp - DNS_NAME], rdi
    mov [rbp - DNS_WHICH], rsi
    mov rbx, rdx
    mov rdi, rdx
    lea rsi, [rel str_type]
    call dt_type_is
    test eax, eax
    jz .bad
    xor eax, eax
    pop rbx
    leave
    ret
.bad:
    mov rdi, [rbp - DNS_NAME]
    mov rsi, [rbp - DNS_WHICH]
    CSTRING rdx, "str"
    mov rcx, rbx
    pop rbx
    leave
    jmp dt_bad_arg
END_FUNC dt_need_str

;; dt_count_args(rdi = the function's name, rsi = how many arguments it was
;;               given, rdx = how many it takes) -> rax = 0
;; Fails: -1
DEF_FUNC dt_count_args
    xor eax, eax
    cmp rsi, rdx
    je .out
    mov rcx, rdx
    mov r9, rsi
    mov rdx, rdi
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "%s() takes exactly %d argument%s (%d given)"
    CSTRING r8, "s"
    CSTRING rax, ""
    cmp rcx, 1
    cmove r8, rax
    call exc_format
    mov rax, -1
.out:
    leave
    ret
END_FUNC dt_count_args

;; ############################################################################
;;                       THE MODULE
;; ############################################################################

;; dt_ready() -> nothing; the names and the types, the first time
DEF_FUNC_LOCAL dt_ready, 8              ; + 1 push = 16, 16-aligned
    push rbx
    cmp qword [rel dt_names], 0
    jne .done
    mov ebx, DTN_COUNT - 1
.name:
    lea rax, [rel dt_name_text]
    mov rdi, [rax + rbx*8]
    call str_intern_cstr
    lea rcx, [rel dt_names]
    mov [rcx + rbx*8], rax
    dec ebx
    jns .name
    CSTRING rdi, "%"
    call str_from_cstr_heap
    mov [rel dt_percent], rax
    CSTRING rdi, "%%"
    call str_from_cstr_heap
    mov [rel dt_percent + 8], rax
    call timedelta_init_type
    call tzinfo_init_type
    call timezone_init_type
    call date_init_type
    call dtime_init_type
    call datetime_init_type
.done:
    pop rbx
    leave
    ret
END_FUNC dt_ready

;; datetime_module_create() -> rax = the _datetime module
DEF_FUNC datetime_module_create
    push rbx
    push r12
    call dt_ready
    call dict_new
    mov r12, rax
    xor ebx, ebx
.entry:
    lea rax, [rel dt_module_entries]
    mov rdi, [rax + rbx]
    mov rsi, [rax + rbx + 8]
    mov rdx, r12
    call core_publish
    add rbx, 16
    cmp rbx, dt_module_entries_end - dt_module_entries
    jb .entry
    CSTRING rdi, "UTC"
    mov rsi, [rel timezone_utc]
    mov rdx, r12
    call core_publish
    CSTRING rdi, "__doc__"
    CSTRING rsi, "Fast implementation of the datetime type."
    mov rdx, r12
    call core_publish_str
    CSTRING rdi, "_datetime"
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rdi, r12
    mov r12, rax
    call obj_decref
    mov rdi, rbx
    call obj_decref
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC datetime_module_create

section .rodata
dt_month_days:  db 0, 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31
align 2
dt_days_before: dw 0, 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334

dt_state_sizes: db 0, DT_DATE_BYTES, DT_TIME_BYTES, DT_BOTH_BYTES
align 8
dt_part_names:  dq 0, dt_m_date, dt_m_time, dt_m_datetime
dt_f_million:   dq 1000000.0
dt_f_min:       dq -9223372036854775808.0
dt_f_max:       dq 9223372036854775808.0

%macro DT_TEXT 1-*
    %rep %0
        %defstr %%s %1
        %%n_%1: db %%s, 0
        %rotate 1
    %endrep
align 8
dt_name_text:
    %rep %0
        dq %%n_%1
        %rotate 1
    %endrep
%endmacro
DT_TEXT DT_NAME_LIST

dt_s_auto:      db "auto", 0
dt_s_hours:     db "hours", 0
dt_s_minutes:   db "minutes", 0
dt_s_seconds:   db "seconds", 0
dt_s_milli:     db "milliseconds", 0
dt_s_micro:     db "microseconds", 0
align 8
dt_timespecs:   dq dt_s_auto, dt_s_hours, dt_s_minutes, dt_s_seconds, dt_s_milli, dt_s_micro

dt_m_date:      db "date", 0
dt_m_datetime:  db "datetime", 0
dt_m_time:      db "time", 0
dt_m_timedelta: db "timedelta", 0
dt_m_tzinfo:    db "tzinfo", 0
dt_m_timezone:  db "timezone", 0
dt_m_minyear:   db "MINYEAR", 0
dt_m_maxyear:   db "MAXYEAR", 0
align 8
dt_module_entries:
    dq dt_m_date, date_type
    dq dt_m_datetime, datetime_type
    dq dt_m_time, dtime_type
    dq dt_m_timedelta, timedelta_type
    dq dt_m_tzinfo, tzinfo_type
    dq dt_m_timezone, timezone_type
    dq dt_m_minyear, V_INT(1)
    dq dt_m_maxyear, V_INT(9999)
dt_module_entries_end:

section .bss
alignb 8
global dt_names
dt_names:       resq DTN_COUNT
dt_percent:     resq 2
