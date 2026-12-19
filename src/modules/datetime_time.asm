; datetime_time.asm - datetime.time, and what a time and a datetime share.

%include "macros.inc"
%include "object.inc"
%include "methodinit.inc"
%include "clinic.inc"
%include "datetime.inc"

extern add_new_staticmethod
extern builtin_func_new_checked
extern classmethod_descriptor_type
extern clinic_bind
extern core_publish
extern core_publish_str
extern date_format
extern date_max
extern date_min
extern date_str
extern delta_make
extern dict_add_getset
extern dict_new
extern dict_set_str
extern dt_bad_iso
extern dt_bind
extern dt_clear
extern dt_compare
extern dt_count_args
extern dt_dealloc
extern dt_format_arg
extern dt_from_state
extern dt_hash
extern dt_int
extern dt_ints
extern dt_load
extern dt_make
extern dt_make_like
extern dt_need_str
extern dt_offset
extern dt_parse_time
extern dt_pickled
extern dt_put_offset
extern dt_put_time
extern dt_repr_end
extern dt_state
extern dt_strftime
extern dt_timespec
extern dt_traverse
extern dt_type_is
extern dt_tz_ask
extern dt_tz_name
extern exc_TypeError_type
extern exc_ValueError_type
extern gc_alloc
extern gc_track
extern instance_setattr
extern mn___format__
extern mn___reduce__
extern mn___reduce_ex__
extern new_check_class
extern obj_decref
extern str_intern_cstr
extern str_new
extern str_type
extern str_vformat
extern timedelta_type
extern tuple_new
extern type_stamp_methods
extern type_type

section .text

;; time_construct(rdi = type, rsi = arguments, rdx = how many) -> rax = a time
;; Fails: 0
TCN_TYPE  equ 8
TCN_STATE equ 24                ; ten bytes of it
TCN_SLOTS equ 72                ; hour, minute, second, microsecond, tzinfo,
                                ; fold
TCN_F     equ 144
TCN_N     equ 152
TCN_FRAME equ 152               ; + 1 push = 160, 16-aligned
DEF_FUNC_LOCAL time_construct, TCN_FRAME
    push rbx
    mov rbx, rsi
    mov [rbp - TCN_TYPE], rdi
    mov [rbp - TCN_N], rdx
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .counted
    sub rdx, [rax + PyTupleObject.ob_size]
.counted:
    lea rax, [rdx - 1]
    cmp rax, 1
    ja .numbers
    xor eax, eax
    cmp rdx, 2
    jne .no_tz
    mov rax, [rbx + 8]
.no_tz:
    mov [rbp - TCN_F + DtF.tz], rax
    mov rdi, [rbx]
    mov esi, DT_TIME
    lea rdx, [rbp - TCN_STATE]
    call dt_pickled             ; err: rax is negative then
    test rax, rax
    jz .numbers
    mov qword [gs:ThreadState.kw_names_pending], 0
    js .fail
    mov rdi, [rbp - TCN_TYPE]
    lea rsi, [rbp - TCN_STATE]
    mov rdx, [rbp - TCN_F + DtF.tz]
    mov ecx, DT_TIME
    call dt_from_state          ; err: 0 is the answer then
    jmp .out
.numbers:
    xor eax, eax
    lea rdi, [rbp - TCN_F]
    mov ecx, DtF_size / 8
    rep stosq
    mov rdi, rbx
    mov rsi, [rbp - TCN_N]
    lea rdx, [rel time_spec]
    lea rcx, [rbp - TCN_SLOTS]
    mov r8d, 4
    call dt_bind
    ERR_M1 .fail
    lea rdi, [rbp - TCN_SLOTS]
    lea rsi, [rbp - TCN_F]
    call time_fields
    ERR_M1 .fail
    mov rdi, [rbp - TCN_TYPE]
    lea rsi, [rbp - TCN_F]
    mov edx, DT_TIME
    call dt_make                ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC time_construct

;; time_fields(rdi = the slots for hour, minute, second, microsecond, tzinfo
;;             and fold, rsi = a DtF) -> rax = 0; one not given stays
;; Fails: -1
DEF_FUNC time_fields
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    lea rsi, [r12 + DtF.hour]
    mov edx, 4
    call dt_ints
    ERR_M1 .out
    mov rax, [rbx + 32]
    test rax, rax
    jz .fold
    mov [r12 + DtF.tz], rax
.fold:
    lea rdi, [rbx + 40]
    lea rsi, [r12 + DtF.fold]
    mov edx, 1
    call dt_ints                ; err: -1 is the answer then
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC time_fields

;; time_new(rdi = args, rsi = how many) -> rax = time.__new__()'s answer
;; Fails: 0
DEF_FUNC_LOCAL time_new
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel dtime_type]
    call new_check_class
    ERR_NULL .out
    mov rdi, rax
    lea rsi, [rbx + ARG1]
    lea rdx, [r12 - 1]
    call time_construct         ; err: 0 is the answer then
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC time_new

;; time_fromisoformat(rdi = args) -> rax = the time a string spells
;; Fails: 0
TFI_F     equ 72
TFI_FRAME equ 72                ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL time_fromisoformat, TFI_FRAME
    push rbx
    mov rbx, rdi
    mov rdi, [rdi + ARG1]
    lea rsi, [rel str_type]
    call dt_type_is
    test eax, eax
    jz .not_str
    mov rdi, [rbx + ARG1]
    mov rsi, [rdi + PyStrObject.ob_size]
    lea rdi, [rdi + PyStrObject.data]
    cmp byte [rdi], 'T'
    jne .clock
    inc rdi
    dec rsi
.clock:
    lea rdx, [rbp - TFI_F]
    mov qword [rdx + DtF.fold], 0
    call dt_parse_time          ; err: rax is negative then
    test rax, rax
    js .fail
    jz .invalid
    mov rdi, [rbx]
    lea rsi, [rbp - TFI_F]
    mov edx, DT_TIME
    call dt_make_like           ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, [rbp - TFI_F + DtF.tz]
    call obj_decref
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
.invalid:
    mov rdi, [rbx + ARG1]
    pop rbx
    leave
    jmp dt_bad_iso
.not_str:
    SET_EXC exc_TypeError_type, "fromisoformat: argument must be str"
.fail:
    RET_NULL
    jmp .out
END_FUNC time_fromisoformat

;; time_richcompare(rdi = a time, rsi = Value, edx = PY_*) -> rax = bool
;; Fails: 0?
TRI_FRAME equ 8                 ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL time_richcompare, TRI_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    mov rdi, rsi
    lea rsi, [rel dtime_type]
    call dt_type_is
    test eax, eax
    jz .out
    mov rdi, rbx
    mov rsi, r12
    mov edx, r13d
    call dt_compare             ; err: 0 is the answer then
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC time_richcompare

;; ############################################################################
;;                       TEXT
;; ############################################################################

;; time_repr(rdi = a time) -> rax = str
;; Fails: 0
TRE_ARGS  equ 40
TRE_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL time_repr, TRE_FRAME
    push rbx
    mov rbx, rdi
    mov rax, [rdi + PyObject.ob_type]
    mov [rbp - TRE_ARGS], rax
    movzx eax, byte [rdi + PyDt.hour]
    mov [rbp - TRE_ARGS + 8], rax
    movzx eax, byte [rdi + PyDt.minute]
    mov [rbp - TRE_ARGS + 16], rax
    movzx ecx, byte [rdi + PyDt.second]
    mov [rbp - TRE_ARGS + 24], rcx
    mov eax, [rdi + PyDt.microsecond - 1]
    bswap eax
    and eax, 0xFFFFFF
    mov [rbp - TRE_ARGS + 32], rax
    CSTRING rdi, "%N(%d, %d, %d, %d"
    test eax, eax
    jnz .format
    CSTRING rdi, "%N(%d, %d, %d"
    test ecx, ecx
    jnz .format
    CSTRING rdi, "%N(%d, %d"
.format:
    lea rsi, [rbp - TRE_ARGS]
    call str_vformat
    ERR_NULL .out
    mov rdi, rax
    mov rsi, [rbx + PyDt.tzinfo]
    movzx edx, byte [rbx + PyDt.fold]
    xor ecx, ecx
    call dt_repr_end            ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
END_FUNC time_repr

;; time_isoformat(rdi = args, rsi = how many) -> rax = str
;; Fails: 0
TIS_SLOT  equ 8
TIS_F     equ 80
TIS_BUF   equ 136
TIS_FRAME equ 136               ; + 1 push = 144, 16-aligned
DEF_FUNC_LOCAL time_isoformat, TIS_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rel time_iso_spec]
    lea rcx, [rbp - TIS_SLOT]
    call clinic_bind
    ERR_M1 .fail
    mov rdx, [rbp - TIS_SLOT]
    test rdx, rdx
    jz .spec
    CSTRING rdi, "isoformat"
    mov esi, 1
    call dt_need_str
    ERR_M1 .fail
.spec:
    mov rdi, [rbp - TIS_SLOT]
    call dt_timespec
    ERR_M1 .fail
    mov [rbp - TIS_SLOT], rax
    mov rdi, rbx
    lea rsi, [rbp - TIS_F]
    call dt_load
    lea rdi, [rbp - TIS_BUF]
    lea rsi, [rbp - TIS_F]
    mov edx, [rbp - TIS_SLOT]
    call dt_put_time
    mov esi, ':'
    mov rdx, [rbx + PyDt.tzinfo]
    LOAD_NONE rcx
    call dt_put_offset
    ERR_NULL .fail
    lea rdi, [rbp - TIS_BUF]
    mov rsi, rax
    sub rsi, rdi
    call str_new
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC time_isoformat

;; time_strftime(rdi = args, rsi = how many) -> rax = str
;; Fails: 0
TSF_FMT   equ 8
TSF_TUPLE equ 16
TSF_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL time_strftime, TSF_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rbp - TSF_FMT]
    call dt_format_arg
    ERR_M1 .fail
    ; The year is 1900, the first strftime() has no doubts about.
    mov edi, 9
    call tuple_new
    mov [rbp - TSF_TUPLE], rax
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, V_INT(1900)
    mov [rcx], rdx
    mov rdx, V_INT(1)
    mov [rcx + 8], rdx
    mov [rcx + 16], rdx
    mov [rcx + 56], rdx
    movzx edx, byte [rbx + PyDt.hour]
    DT_INT rsi, rdx
    mov [rcx + 24], rsi
    movzx edx, byte [rbx + PyDt.minute]
    DT_INT rsi, rdx
    mov [rcx + 32], rsi
    movzx edx, byte [rbx + PyDt.second]
    DT_INT rsi, rdx
    mov [rcx + 40], rsi
    mov rdx, V_INT(0)
    mov [rcx + 48], rdx
    mov rdx, V_INT(-1)
    mov [rcx + 64], rdx
    mov rdi, rbx
    mov rsi, [rbp - TSF_FMT]
    mov rdx, rax
    LOAD_NONE rcx
    call dt_strftime            ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, [rbp - TSF_TUPLE]
    call obj_decref
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC time_strftime

;; ############################################################################
;;                       FIELDS AND METHODS
;; ############################################################################

;; time_hour(rdi = a time or datetime) -> rax = int
;; ABI: leaf
DT_GETTER time_hour, hour
;; time_minute(rdi = a time or datetime) -> rax = int
;; ABI: leaf
DT_GETTER time_minute, minute
;; time_second(rdi = a time or datetime) -> rax = int
;; ABI: leaf
DT_GETTER time_second, second
;; time_fold(rdi = a time or datetime) -> rax = int
;; ABI: leaf
DT_GETTER time_fold, fold

;; time_microsecond(rdi = a time or datetime) -> rax = int
;; ABI: leaf
DEF_FUNC_BARE_LOCAL time_microsecond
    mov eax, [rdi + PyDt.microsecond - 1]
    bswap eax
    and eax, 0xFFFFFF
    mov rcx, V_INT(0)
    add rax, rcx
    ret
END_FUNC time_microsecond

;; time_tzinfo(rdi = a time or datetime) -> rax = its tzinfo or None
;; ABI: leaf
DEF_FUNC_BARE_LOCAL time_tzinfo
    mov rax, [rdi + PyDt.tzinfo]
    test rax, rax
    jz .none
    INCREF_OBJ rax, rcx
    ret
.none:
    LOAD_NONE rax
    ret
END_FUNC time_tzinfo

;; time_utcoffset(rdi = args; a time or datetime) -> rax = a timedelta or None
;; Fails: 0
DEF_FUNC_BARE_LOCAL time_utcoffset
    mov rdi, [rdi]
    jmp dt_offset
END_FUNC time_utcoffset

;; time_dst(rdi = args; a time or datetime) -> rax = a timedelta or None
;; Fails: 0
DEF_FUNC_BARE_LOCAL time_dst
    mov rdi, [rdi]
    LOAD_NONE rdx
    cmp word [rdi + PyDt.year], 0
    cmovne rdx, rdi
    mov rdi, [rdi + PyDt.tzinfo]
    mov esi, DTN_dst
    jmp dt_tz_ask
END_FUNC time_dst

;; time_tzname(rdi = args; a time or datetime) -> rax = a str or None
;; Fails: 0
DEF_FUNC_BARE_LOCAL time_tzname
    mov rdi, [rdi]
    LOAD_NONE rsi
    cmp word [rdi + PyDt.year], 0
    cmovne rsi, rdi
    mov rdi, [rdi + PyDt.tzinfo]
    jmp dt_tz_name
END_FUNC time_tzname

;; time_replace(rdi = args, rsi = how many) -> rax = the time with some fields
;;   changed
;; Fails: 0
TRL_SLOTS equ 48
TRL_F     equ 120
TRL_FRAME equ 120               ; + 1 push = 128, 16-aligned
DEF_FUNC_LOCAL time_replace, TRL_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rel time_replace_spec]
    lea rcx, [rbp - TRL_SLOTS]
    mov r8d, 4
    call dt_bind
    ERR_M1 .fail
    mov rdi, rbx
    lea rsi, [rbp - TRL_F]
    call dt_load
    lea rdi, [rbp - TRL_SLOTS]
    lea rsi, [rbp - TRL_F]
    call time_fields
    ERR_M1 .fail
    cmp qword [rbp - TRL_F + DtF.fold], 2
    jae .bad_fold
    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rbp - TRL_F]
    mov edx, DT_TIME
    call dt_make_like           ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.bad_fold:
    SET_EXC exc_ValueError_type, "fold must be either 0 or 1"
.fail:
    RET_NULL
    jmp .out
END_FUNC time_replace

;; time_reduce_ex(rdi = args, rsi = how many) -> rax = (type, state), for a
;;   time or a datetime
;; Fails: 0
TRX_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL time_reduce_ex, TRX_FRAME
    push rbx
    mov rbx, rdi
    CSTRING rdi, "__reduce_ex__"
    dec rsi
    mov edx, 1
    call dt_count_args
    ERR_M1 .fail
    mov rdi, [rbx + ARG1]
    call dt_int                 ; err: rdx is negative then
    test rdx, rdx
    js .fail
    mov edx, eax
    mov rdi, [rbx]
    call time_state
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC time_reduce_ex

;; time_reduce(rdi = args) -> rax = (type, state), for a time or a datetime
DEF_FUNC_LOCAL time_reduce
    mov rdi, [rdi]
    mov edx, 2
    call time_state
    leave
    ret
END_FUNC time_reduce

;; time_state(rdi = a time or datetime, edx = the pickle protocol) -> rax =
;;   (type, state)
DEF_FUNC_BARE_LOCAL time_state
    mov esi, DT_TIME
    mov eax, DT_BOTH
    cmp word [rdi + PyDt.year], 0
    cmovne esi, eax
    jmp dt_state
END_FUNC time_state

;; dtime_init_type() -> nothing; fills in the type's dict
DEF_FUNC dtime_init_type, 8             ; + 1 push = 16, 16-aligned
    push rbx
    call dict_new
    mov rbx, rax
    mov rdi, rax
    lea rsi, [rel time_new]
    call add_new_staticmethod
    ADD_FN_NK time_n_isoformat, time_isoformat, 1, -1
    ADD_FN_NK time_n_strftime, time_strftime, 1, -1
    ADD_FN_N mn___format__, date_format, 1, -1
    ADD_FN_NK time_n_replace, time_replace, 1, -1
    ADD_CLASSMETHOD_N time_n_fromisoformat, time_fromisoformat, 2, 2
    call time_shared_init
    DT_COMMON_DUNDERS dtime
    ADD_FN_N mn___getattribute__, object_method_getattribute, 2, 2
    CSTRING rdi, "__doc__"
    lea rsi, [rel time_doc]
    mov rdx, rbx
    call core_publish_str
    lea rdi, [rel dtime_type]
    lea rsi, [rel date_min]
    mov edx, DT_TIME
    call dt_make                ; err: in range
    DT_CONST "min"
    lea rdi, [rel dtime_type]
    lea rsi, [rel date_max]
    mov edx, DT_TIME
    call dt_make                ; err: in range
    DT_CONST "max"
    lea rdi, [rel timedelta_type]
    xor esi, esi
    xor edx, edx
    mov ecx, 1
    call delta_make             ; err: in range
    DT_CONST "resolution"
    lea rdi, [rel dtime_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
    pop rbx
    leave
    ret
END_FUNC dtime_init_type

;; time_shared_init(rbx = a type's dict) -> nothing; the methods and fields
;;   datetime.time and datetime.datetime both have
DEF_FUNC time_shared_init
    ADD_FN_N time_n_utcoffset, time_utcoffset, 1, 1
    ADD_FN_N time_n_tzname, time_tzname, 1, 1
    ADD_FN_N time_n_dst, time_dst, 1, 1
    ADD_FN_N mn___reduce_ex__, time_reduce_ex, 1, -1
    ADD_FN_N mn___reduce__, time_reduce, 1, 1
    DT_GETSET time_n_hour, time_hour
    DT_GETSET time_n_minute, time_minute
    DT_GETSET time_n_second, time_second
    DT_GETSET time_n_microsecond, time_microsecond
    DT_GETSET time_n_tzinfo, time_tzinfo
    DT_GETSET time_n_fold, time_fold
    leave
    ret
END_FUNC time_shared_init

section .rodata
CLINIC_SPEC time_spec, "", 0, 0, 5, 5, "hour", "minute", "second", "microsecond", "tzinfo", "fold"
CLINIC_SPEC time_replace_spec, "replace", 0, 0, 5, 5, "hour", "minute", "second", "microsecond", "tzinfo", "fold"
CLINIC_SPEC time_iso_spec, "isoformat", 0, 0, 1, 1, "timespec"
time_doc:
    db "time([hour[, minute[, second[, microsecond[, tzinfo]]]]]) --> a time object", 10, 10
    db "All arguments are optional. tzinfo may be None, or an instance of", 10
    db "a tzinfo subclass. The remaining arguments may be ints.", 10, 0
time_tp_name:       db "datetime.time", 0
time_n_isoformat:   db "isoformat", 0
time_n_strftime:    db "strftime", 0
time_n_replace:     db "replace", 0
time_n_fromisoformat: db "fromisoformat", 0
time_n_utcoffset:   db "utcoffset", 0
time_n_tzname:      db "tzname", 0
time_n_dst:         db "dst", 0
time_n_hour:        db "hour", 0
time_n_minute:      db "minute", 0
time_n_second:      db "second", 0
time_n_microsecond: db "microsecond", 0
time_n_tzinfo:      db "tzinfo", 0
time_n_fold:        db "fold", 0

section .data
DT_TYPE dtime_type, time_tp_name, PyDt_size, dt_dealloc, time_repr, date_str, dt_hash, time_richcompare, time_construct, 0, 0, TYPE_FLAG_BASETYPE | TYPE_FLAG_OWN_FORMAT, dt_traverse, dt_clear
