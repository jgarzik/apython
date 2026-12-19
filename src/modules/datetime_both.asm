; datetime_both.asm - datetime.datetime, a date and a time in one, and the local
; time zone.

%include "macros.inc"
%include "object.inc"
%include "methodinit.inc"
%include "clinic.inc"
%include "datetime.inc"

extern add_new_staticmethod
extern bool_false
extern bool_true
extern builtin_func_new_checked
extern classmethod_descriptor_type
extern clinic_bind
extern core_publish
extern core_publish_str
extern date_ctime
extern date_max
extern date_min
extern date_type
extern delta_make
extern deprecation_warn
extern dict_add_getset
extern dict_new
extern dict_set_str
extern dt_bad_arg
extern dt_bind
extern dt_bad_iso
extern dt_broken_down
extern dt_call_method
extern dt_check_tz
extern dt_clear
extern dt_compare
extern dt_count_args
extern dt_dealloc
extern dt_delta_us
extern dt_from_state
extern dt_hash
extern dt_ints
extern dt_load
extern dt_make
extern dt_make_like
extern dt_names
extern dt_need_str
extern dt_offset
extern dt_ord_to_ymd
extern dt_parse_date
extern dt_parse_time
extern dt_pickled
extern dt_put_date
extern dt_put_offset
extern dt_put_time
extern dt_repr_end
extern dt_struct_time
extern dt_timespec
extern dt_timestamp
extern dt_total_us
extern dt_traverse
extern dt_type_is
extern dt_tz_ask
extern dt_ymd_to_ord
extern dtime_type
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_format
extern float_from_f64
extern gc_alloc
extern gc_track
extern import_module
extern instance_setattr
extern int_true_divide
extern mn___add__
extern mn___radd__
extern mn___rsub__
extern mn___sub__
extern new_check_class
extern obj_decref
extern str_from_cstr_heap
extern str_intern_cstr
extern str_new
extern str_type
extern str_vformat
extern time_fields
extern time_shared_init
extern timedelta_type
extern timezone_new_checked
extern timezone_utc
extern type_stamp_methods
extern type_type
extern val_from_i64

extern clock_gettime

DT_EPOCH_SECONDS equ DT_EPOCH * DT_DAY_SECONDS

section .text

;; ############################################################################
;;                       BUILDING ONE
;; ############################################################################

;; datetime_construct(rdi = type, rsi = arguments, rdx = how many) -> rax = a
;;   datetime
;; Fails: 0
DCR_TYPE  equ 8
DCR_STATE equ 24                ; ten bytes of it
DCR_SLOTS equ 96                ; year, month, day, hour, minute, second,
                                ; microsecond, tzinfo, fold
DCR_F     equ 168
DCR_N     equ 176
DCR_FRAME equ 184               ; + 1 push = 192, 16-aligned
DEF_FUNC_LOCAL datetime_construct, DCR_FRAME
    push rbx
    mov rbx, rsi
    mov [rbp - DCR_TYPE], rdi
    mov [rbp - DCR_N], rdx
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
    mov [rbp - DCR_F + DtF.tz], rax
    mov rdi, [rbx]
    mov esi, DT_BOTH
    lea rdx, [rbp - DCR_STATE]
    call dt_pickled             ; err: rax is negative then
    test rax, rax
    jz .numbers
    mov qword [gs:ThreadState.kw_names_pending], 0
    js .fail
    mov rdi, [rbp - DCR_TYPE]
    lea rsi, [rbp - DCR_STATE]
    mov rdx, [rbp - DCR_F + DtF.tz]
    mov ecx, DT_BOTH
    call dt_from_state          ; err: 0 is the answer then
    jmp .out
.numbers:
    xor eax, eax
    lea rdi, [rbp - DCR_F]
    mov ecx, DtF_size / 8
    rep stosq
    mov rdi, rbx
    mov rsi, [rbp - DCR_N]
    lea rdx, [rel datetime_spec]
    lea rcx, [rbp - DCR_SLOTS]
    mov r8d, 7
    call dt_bind
    ERR_M1 .fail
    lea rdi, [rbp - DCR_SLOTS]
    lea rsi, [rbp - DCR_F]
    call datetime_fields
    ERR_M1 .fail
    mov rdi, [rbp - DCR_TYPE]
    lea rsi, [rbp - DCR_F]
    mov edx, DT_BOTH
    call dt_make                ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC datetime_construct

;; datetime_fields(rdi = nine slots, rsi = a DtF) -> rax = 0; one not given
;;   stays
;; Fails: -1
DEF_FUNC_LOCAL datetime_fields
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov edx, 3
    call dt_ints
    ERR_M1 .out
    lea rdi, [rbx + 24]
    mov rsi, r12
    call time_fields            ; err: -1 is the answer then
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC datetime_fields

;; datetime_new(rdi = args, rsi = how many) -> rax = datetime.__new__()'s answer
;; Fails: 0
DEF_FUNC_LOCAL datetime_new
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel datetime_type]
    call new_check_class
    ERR_NULL .out
    mov rdi, rax
    lea rsi, [rbx + ARG1]
    lea rdx, [r12 - 1]
    call datetime_construct     ; err: 0 is the answer then
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC datetime_new

;; ############################################################################
;;                       THE LOCAL ZONE
;; ############################################################################

;; Seconds here count from the first day there is, as ordinals do.

;; dt_seconds(rdi = a DtF) -> rax = its seconds, rdx = 0
;; Fails: rdx = -1
DEF_FUNC_LOCAL dt_seconds, 8            ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + DtF.year]
    lea rax, [rdi - 1]
    cmp rax, 9999
    jae .range
    mov esi, [rbx + DtF.month]
    mov edx, [rbx + DtF.day]
    call dt_ymd_to_ord
    imul rax, rax, 24
    add rax, [rbx + DtF.hour]
    imul rax, rax, 60
    add rax, [rbx + DtF.minute]
    imul rax, rax, 60
    add rax, [rbx + DtF.second]
    xor edx, edx
.out:
    pop rbx
    leave
    ret
.range:
    mov rdx, rdi
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "year %d is out of range"
    call exc_format
    mov rdx, -1
    jmp .out
END_FUNC dt_seconds

;; dt_local(rdi = seconds in UTC) -> rax = the local time then, in seconds, rdx
;;   = 0
;; Fails: rdx = -1
DLO_F     equ 72
DLO_FRAME equ 80                ; + 0 pushes = 80, 16-aligned
DEF_FUNC_LOCAL dt_local, DLO_FRAME
    mov rax, DT_EPOCH_SECONDS
    sub rdi, rax
    mov esi, 1
    lea rdx, [rbp - DLO_F]
    call dt_broken_down
    ERR_M1 .fail
    lea rdi, [rbp - DLO_F]
    call dt_seconds             ; err: rdx is the answer then
    leave
    ret
.fail:
    mov rdx, -1
    leave
    ret
END_FUNC dt_local

;; dt_to_utc(rdi = a local time in seconds, esi = its fold) -> rax = when that
;;   is in UTC, rdx = 0
;; Fails: rdx = -1
;; Local time = local(u) is solved for u with the two offsets in force around
;; it.  In a gap neither solves it, and the fold picks one.
DTG_T     equ 8
DTG_FOLD  equ 16
DTG_A     equ 24
DTG_U1    equ 32
DTG_T1    equ 40
DTG_U2    equ 48
DTG_FRAME equ 56                ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL dt_to_utc, DTG_FRAME
    push rbx
    mov [rbp - DTG_T], rdi
    mov [rbp - DTG_FOLD], rsi
    call dt_local               ; err: rdx is negative then
    test rdx, rdx
    js .out
    mov rcx, [rbp - DTG_T]
    sub rax, rcx
    mov [rbp - DTG_A], rax
    mov rdi, rcx
    sub rdi, rax
    mov [rbp - DTG_U1], rdi
    call dt_local               ; err: rdx is negative then
    test rdx, rdx
    js .out
    mov [rbp - DTG_T1], rax
    mov rbx, rax
    sub rbx, [rbp - DTG_U1]     ; rbx = the other offset
    cmp rax, [rbp - DTG_T]
    jne .second
    ; That is one solution; with a fold there can be another a day away.
    mov rdi, [rbp - DTG_U1]
    lea rax, [rdi - DT_DAY_SECONDS]
    add rdi, DT_DAY_SECONDS
    cmp dword [rbp - DTG_FOLD], 0
    cmove rdi, rax
    mov [rbp - DTG_U2], rdi
    call dt_local               ; err: rdx is negative then
    test rdx, rdx
    js .out
    mov rbx, rax
    sub rbx, [rbp - DTG_U2]
    cmp rbx, [rbp - DTG_A]
    je .first
.second:
    mov rdi, [rbp - DTG_T]
    sub rdi, rbx
    mov [rbp - DTG_U2], rdi
    call dt_local               ; err: rdx is negative then
    test rdx, rdx
    js .out
    mov rcx, [rbp - DTG_T]
    cmp rax, rcx
    mov rax, [rbp - DTG_U2]
    je .done
    cmp [rbp - DTG_T1], rcx
    je .first
    mov rcx, [rbp - DTG_U1]
    mov rsi, rax
    cmp rcx, rax
    cmovg rax, rcx              ; the later
    cmovl rsi, rcx              ; the earlier
    cmp dword [rbp - DTG_FOLD], 0
    cmovne rax, rsi
    jmp .done
.first:
    mov rax, [rbp - DTG_U1]
.done:
    xor edx, edx
.out:
    pop rbx
    leave
    ret
END_FUNC dt_to_utc

;; dt_local_zone(rdi = seconds since the epoch) -> rax = a timezone with the
;;   local zone's offset and name at that moment
;; Fails: 0
DLZ_F     equ 72
DLZ_FRAME equ 80                ; + 2 pushes = 96, 16-aligned
DEF_FUNC_LOCAL dt_local_zone, DLZ_FRAME
    push rbx
    push r12
    mov esi, 1
    lea rdx, [rbp - DLZ_F]
    call dt_broken_down
    ERR_M1 .fail
    mov rbx, rcx                ; rbx = the offset
    xor r12d, r12d              ; r12 = the name, or 0
    test rdx, rdx
    jz .named
    mov rdi, rdx
    call str_from_cstr_heap
    mov r12, rax
.named:
    lea rdi, [rel timedelta_type]
    xor esi, esi
    mov rdx, rbx
    xor ecx, ecx
    call delta_make             ; err: libc's offsets are in range
    mov rbx, rax
    mov rdi, rax
    mov rsi, r12
    call timezone_new_checked   ; err: 0 is the answer then
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rdi, r12
    XDECREF_V rdi, rcx
    mov rax, rbx
.out:
    pop r12
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC dt_local_zone

;; dt_zone_of_local(rdi = a naive datetime) -> rax = the local zone as it is
;;   then, a timezone
;; Fails: 0
DZL_SECS  equ 8
DZL_FIRST equ 16
DZL_F     equ 88
DZL_FRAME equ 88                ; + 1 push = 96, 16-aligned
DEF_FUNC_LOCAL dt_zone_of_local, DZL_FRAME
    push rbx
    lea rsi, [rbp - DZL_F]
    call dt_load
    lea rdi, [rbp - DZL_F]
    call dt_seconds             ; err: a datetime's year is in range
    mov [rbp - DZL_SECS], rax
    mov rdi, rax
    mov ebx, [rbp - DZL_F + DtF.fold]
    mov esi, ebx
    call dt_to_utc              ; err: rdx is negative then
    test rdx, rdx
    js .fail
    mov [rbp - DZL_FIRST], rax
    mov rdi, [rbp - DZL_SECS]
    mov esi, ebx
    xor esi, 1
    call dt_to_utc              ; err: rdx is negative then
    test rdx, rdx
    js .fail
    mov rdi, [rbp - DZL_FIRST]
    cmp rax, rdi
    je .found
    ; In a gap the two come out the wrong way round.
    setg cl
    cmp cl, bl
    cmove rdi, rax
.found:
    mov rax, DT_EPOCH_SECONDS
    sub rdi, rax
    call dt_local_zone          ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC dt_zone_of_local

;; dt_from_seconds(rdi = class, rsi = seconds since the epoch, rdx =
;;                 microseconds, rcx = a tzinfo, or 0 for a naive one, r8 = 1
;;                 for local time, 0 for UTC) -> rax = a datetime
;; Fails: 0
DFS_CLS   equ 8
DFS_SECS  equ 16
DFS_LOCAL equ 24
DFS_F     equ 96
DFS_PROBE equ 104
DFS_FRAME equ 104               ; + 1 push = 112, 16-aligned
DEF_FUNC_LOCAL dt_from_seconds, DFS_FRAME
    push rbx
    mov [rbp - DFS_CLS], rdi
    mov [rbp - DFS_SECS], rsi
    mov [rbp - DFS_LOCAL], r8
    mov [rbp - DFS_F + DtF.us], rdx
    mov [rbp - DFS_F + DtF.tz], rcx
    mov qword [rbp - DFS_F + DtF.fold], 0
    mov rdi, rsi
    mov esi, r8d
    lea rdx, [rbp - DFS_F]
    call dt_broken_down
    ERR_M1 .fail
    cmp qword [rbp - DFS_F + DtF.second], 59
    jbe .no_leap_second
    mov qword [rbp - DFS_F + DtF.second], 59
.no_leap_second:
    cmp qword [rbp - DFS_LOCAL], 0
    je .make
    ; The second of two equal local times, if the clock went back less than a
    ; day ago.
    lea rdi, [rbp - DFS_F]
    call dt_seconds             ; err: rdx is negative then
    test rdx, rdx
    js .fail
    mov rbx, rax                ; rbx = the local time
    mov rdi, DT_EPOCH_SECONDS - DT_DAY_SECONDS
    add rdi, [rbp - DFS_SECS]
    call dt_local               ; err: rdx is negative then
    test rdx, rdx
    js .fail
    mov rdi, rbx
    sub rdi, rax
    sub rdi, DT_DAY_SECONDS
    jns .make
    mov rax, DT_EPOCH_SECONDS
    add rdi, rax
    add rdi, [rbp - DFS_SECS]
    call dt_local               ; err: rdx is negative then
    test rdx, rdx
    js .fail
    cmp rax, rbx
    jne .make
    mov qword [rbp - DFS_F + DtF.fold], 1
.make:
    mov rdi, [rbp - DFS_CLS]
    lea rsi, [rbp - DFS_F]
    mov edx, DT_BOTH
    call dt_make_like           ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC dt_from_seconds

;; ############################################################################
;;                       OTHER WAYS TO MAKE ONE
;; ############################################################################

;; dt_at(rdi = class, rsi = a tzinfo or None or 0, rdx = seconds, rcx =
;;       microseconds) -> rax = a datetime there, or of local time
;; Fails: 0
DAT_TZ    equ 8
DAT_UTC   equ 16
DAT_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL dt_at, DAT_FRAME
    push rbx
    xor r8d, r8d
    test rsi, rsi
    jz .local
    IS_NONE rsi
    jne .zone
.local:
    inc r8d
    xor esi, esi
.zone:
    mov [rbp - DAT_TZ], rsi
    xchg rdx, rcx
    xchg rsi, rcx
    call dt_from_seconds
    ERR_NULL .out
    cmp qword [rbp - DAT_TZ], 0
    je .out
    mov [rbp - DAT_UTC], rax
    mov rdi, [rbp - DAT_TZ]
    mov esi, DTN_fromutc
    lea rdx, [rbp - DAT_UTC]
    mov ecx, 1
    call dt_call_method         ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, [rbp - DAT_UTC]
    DECREF_V rdi, rcx
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
END_FUNC dt_at

;; dt_clock() -> rax = seconds since the epoch, rcx = microseconds
DCL_SPEC  equ 16
DCL_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL dt_clock, DCL_FRAME
    xor edi, edi                ; CLOCK_REALTIME
    lea rsi, [rbp - DCL_SPEC]
    call clock_gettime wrt ..plt
    mov eax, [rbp - DCL_SPEC + 8]
    xor edx, edx
    mov ecx, 1000
    div ecx
    mov ecx, eax
    mov rax, [rbp - DCL_SPEC]
    leave
    ret
END_FUNC dt_clock

;; datetime_now(rdi = args, rsi = how many) -> rax = the current time
;; Fails: 0
DNO_TZ    equ 8
DNO_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL datetime_now, DNO_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rel datetime_now_spec]
    lea rcx, [rbp - DNO_TZ]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - DNO_TZ]
    call dt_check_tz
    ERR_M1 .fail
    call dt_clock
    mov rdi, rbx
    mov rsi, [rbp - DNO_TZ]
    mov rdx, rax
    call dt_at                  ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC datetime_now

;; datetime_utcnow(rdi = args) -> rax = the current time in UTC, naive
;; Fails: 0
DEF_FUNC_LOCAL datetime_utcnow, 8       ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    CSTRING rdi, "datetime.datetime.utcnow() is deprecated and scheduled for removal in a future version. Use timezone-aware objects to represent datetimes in UTC: datetime.datetime.now(datetime.UTC)."
    call deprecation_warn
    test eax, eax
    jz .fail
    call dt_clock
    mov rdi, rbx
    mov rsi, rax
    mov rdx, rcx
    xor ecx, ecx
    xor r8d, r8d
    call dt_from_seconds        ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC datetime_utcnow

;; datetime_fromtimestamp(rdi = args, rsi = how many) -> rax = the datetime of a
;;   timestamp
;; Fails: 0
DFU_SLOTS equ 16
DFU_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL datetime_fromtimestamp, DFU_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rel datetime_from_spec]
    lea rcx, [rbp - DFU_SLOTS]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - DFU_SLOTS + 8]
    call dt_check_tz
    ERR_M1 .fail
    mov rdi, [rbp - DFU_SLOTS]
    xor esi, esi
    call dt_timestamp           ; err: rdx is negative then
    test rdx, rdx
    js .fail
    mov rdi, rbx
    mov rsi, [rbp - DFU_SLOTS + 8]
    mov rdx, rax
    call dt_at                  ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC datetime_fromtimestamp

;; datetime_utcfromtimestamp(rdi = args, rsi = how many) -> rax = the naive
;;   datetime in UTC of a timestamp
;; Fails: 0
DUF_N     equ 8
DUF_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL datetime_utcfromtimestamp, DUF_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - DUF_N], rsi
    CSTRING rdi, "datetime.datetime.utcfromtimestamp() is deprecated and scheduled for removal in a future version. Use timezone-aware objects to represent datetimes in UTC: datetime.datetime.fromtimestamp(timestamp, datetime.UTC)."
    call deprecation_warn
    test eax, eax
    jz .fail
    CSTRING rdi, "utcfromtimestamp"
    mov rsi, [rbp - DUF_N]
    dec rsi
    mov edx, 1
    call dt_count_args
    ERR_M1 .fail
    mov rdi, [rbx + ARG1]
    xor esi, esi
    call dt_timestamp           ; err: rdx is negative then
    test rdx, rdx
    js .fail
    mov rdi, [rbx]
    mov rsi, rax
    mov rdx, rcx
    xor ecx, ecx
    xor r8d, r8d
    call dt_from_seconds        ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC datetime_utcfromtimestamp

;; datetime_strptime(rdi = args, rsi = how many) -> rax = what
;;   _strptime._strptime_datetime() gives
;; Fails: 0
DSP_MOD   equ 8
DSP_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL datetime_strptime, DSP_FRAME
    push rbx
    mov rbx, rdi
    CSTRING rdi, "strptime"
    dec rsi
    mov edx, 2
    call dt_count_args
    ERR_M1 .fail
    CSTRING rdi, "strptime"
    mov esi, 1
    mov rdx, [rbx + ARG1]
    call dt_need_str
    ERR_M1 .fail
    CSTRING rdi, "strptime"
    mov esi, 2
    mov rdx, [rbx + ARG2]
    call dt_need_str
    ERR_M1 .fail
    mov rdi, [rel dt_names + DTN__strptime*8]
    xor esi, esi
    xor edx, edx
    call import_module
    ERR_NULL .fail
    mov [rbp - DSP_MOD], rax
    mov rdi, rax
    mov esi, DTN__strptime_datetime
    mov rdx, rbx
    mov ecx, 3
    call dt_call_method         ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, [rbp - DSP_MOD]
    call obj_decref
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC datetime_strptime

;; datetime_combine(rdi = args, rsi = how many) -> rax = a date and a time in
;;   one
;; Fails: 0
DCB_SLOTS equ 24
DCB_F     equ 96
DCB_DATE  equ 168
DCB_FRAME equ 168               ; + 1 push = 176, 16-aligned
DEF_FUNC_LOCAL datetime_combine, DCB_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rel datetime_combine_spec]
    lea rcx, [rbp - DCB_SLOTS]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - DCB_SLOTS]
    lea rsi, [rel date_type]
    call dt_type_is
    test eax, eax
    jz .bad_date
    mov rdi, [rbp - DCB_SLOTS + 8]
    lea rsi, [rel dtime_type]
    call dt_type_is
    test eax, eax
    jz .bad_time
    mov rdi, [rbp - DCB_SLOTS + 8]
    lea rsi, [rbp - DCB_F]
    call dt_load
    mov rdi, [rbp - DCB_SLOTS]
    lea rsi, [rbp - DCB_DATE]
    call dt_load
    mov rax, [rbp - DCB_DATE + DtF.year]
    mov [rbp - DCB_F + DtF.year], rax
    mov rax, [rbp - DCB_DATE + DtF.month]
    mov [rbp - DCB_F + DtF.month], rax
    mov rax, [rbp - DCB_DATE + DtF.day]
    mov [rbp - DCB_F + DtF.day], rax
    mov rax, [rbp - DCB_SLOTS + 16]
    test rax, rax
    jz .make
    mov [rbp - DCB_F + DtF.tz], rax
.make:
    mov rdi, rbx
    lea rsi, [rbp - DCB_F]
    mov edx, DT_BOTH
    call dt_make_like           ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.bad_date:
    mov esi, 1
    CSTRING rdx, "datetime.date"
    mov rcx, [rbp - DCB_SLOTS]
    jmp .refuse
.bad_time:
    mov esi, 2
    CSTRING rdx, "datetime.time"
    mov rcx, [rbp - DCB_SLOTS + 8]
.refuse:
    CSTRING rdi, "combine"
    call dt_bad_arg
.fail:
    RET_NULL
    jmp .out
END_FUNC datetime_combine

;; iso_separator(rdi = text, rsi = its bytes, 7 at least) -> rax = where its
;;   date ends
;; ABI: leaf
;; Most formats are told apart by their fifth and sixth characters.  A week
;; with a weekday after it and one with a time after it can look the same, and
;; the guesses are CPython's.
DEF_FUNC_BARE_LOCAL iso_separator
    mov eax, 7
    cmp rsi, 7
    je .done
    cmp byte [rdi + 4], '-'
    je .dashed
    mov eax, 8
    cmp byte [rdi + 4], 'W'
    jne .done
    ; YYYYWww or YYYYWwwD: times come in pairs of digits, so an odd number of
    ; them from the seventh on holds the weekday.
    mov ecx, 7
.digits:
    cmp rcx, rsi
    jae .counted
    movzx edx, byte [rdi + rcx]
    sub edx, '0'
    cmp edx, 9
    ja .counted
    inc rcx
    jmp .digits
.counted:
    mov rax, rcx
    cmp rcx, 9
    jb .done
    mov eax, 7
    and ecx, 1
    add eax, ecx
    ret
.dashed:
    mov eax, 10
    cmp byte [rdi + 5], 'W'
    jne .done
    mov eax, 8
    cmp rsi, 8
    jbe .done
    cmp byte [rdi + 8], '-'
    jne .done
    mov eax, 10
    cmp rsi, 10
    jbe .done
    movzx edx, byte [rdi + 10]
    sub edx, '0'
    cmp edx, 9
    ja .done
    mov eax, 8
.done:
    ret
END_FUNC iso_separator

;; datetime_fromisoformat(rdi = args) -> rax = the datetime a string spells
;; Fails: 0
DIS_TEXT  equ 8
DIS_LEN   equ 16
DIS_SEP   equ 24
DIS_F     equ 96
DIS_FRAME equ 104               ; + 1 push = 112, 16-aligned
DEF_FUNC_LOCAL datetime_fromisoformat, DIS_FRAME
    push rbx
    mov rbx, rdi
    mov rdi, [rdi + ARG1]
    lea rsi, [rel str_type]
    call dt_type_is
    test eax, eax
    jz .not_str
    mov rdi, [rbx + ARG1]
    cmp qword [rdi + PyStrObject.ob_length], 7
    jb .invalid
    mov rsi, [rdi + PyStrObject.ob_size]
    mov [rbp - DIS_LEN], rsi
    lea rdi, [rdi + PyStrObject.data]
    mov [rbp - DIS_TEXT], rdi
    call iso_separator
    mov [rbp - DIS_SEP], rax
    mov rdi, [rbp - DIS_TEXT]
    mov rsi, rax
    lea rdx, [rbp - DIS_F]
    call dt_parse_date
    test eax, eax
    jnz .invalid
    xor eax, eax
    mov [rbp - DIS_F + DtF.hour], rax
    mov [rbp - DIS_F + DtF.minute], rax
    mov [rbp - DIS_F + DtF.second], rax
    mov [rbp - DIS_F + DtF.us], rax
    mov [rbp - DIS_F + DtF.tz], rax
    mov [rbp - DIS_F + DtF.fold], rax
    mov rsi, [rbp - DIS_LEN]
    mov rcx, [rbp - DIS_SEP]
    sub rsi, rcx
    jle .make
    ; Any one character separates the two.
    mov rdi, [rbp - DIS_TEXT]
    add rdi, rcx
.character:
    inc rdi
    dec rsi
    cmp byte [rdi], -64         ; signed: a continuation byte is below it
    jl .character
    lea rdx, [rbp - DIS_F]
    call dt_parse_time          ; err: rax is negative then
    test rax, rax
    js .fail
    jz .invalid
.make:
    mov rdi, [rbx]
    lea rsi, [rbp - DIS_F]
    mov edx, DT_BOTH
    call dt_make_like           ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, [rbp - DIS_F + DtF.tz]
    XDECREF_V rdi, rcx
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
.not_str:
    SET_EXC exc_TypeError_type, "fromisoformat: argument must be str"
.fail:
    RET_NULL
    jmp .out
.invalid:
    mov rdi, [rbx + ARG1]
    pop rbx
    leave
    jmp dt_bad_iso
END_FUNC datetime_fromisoformat

;; ############################################################################
;;                       ARITHMETIC
;; ############################################################################

;; dt_shift_us(rdi = a datetime, rsi = days, rdx = microseconds, rcx = a DtF)
;;   -> rax = 0 with the DtF holding the datetime that much later
;; Fails: -1
DEF_FUNC_LOCAL dt_shift_us
    push rbx
    push r12
    mov rbx, rcx
    mov r12, rsi
    push rdx
    push rdx
    mov rsi, rcx
    call dt_load
    pop rdx
    pop rdx
    imul rax, [rbx + DtF.hour], 3600
    imul rcx, [rbx + DtF.minute], 60
    add rax, rcx
    add rax, [rbx + DtF.second]
    imul rax, rax, 1000000
    add rax, [rbx + DtF.us]
    add rax, rdx
    ; rax = microseconds from the old midnight, of which whole days go to r12.
    mov rcx, DT_DAY_SECONDS * 1000000
    cmp rax, rcx
    jb .same_day
    cqo
    idiv rcx
    test rdx, rdx
    jns .floored
    add rdx, rcx
    dec rax
.floored:
    add r12, rax
    mov rax, rdx
.same_day:
    ; Below 2**37, so multiplying by the rounded-up reciprocal is exact.
    mov r8, rax
    mov rcx, (1 << 63) / 500000 + 1
    mul rcx                     ; rdx = seconds
    imul rcx, rdx, 1000000
    sub r8, rcx
    mov [rbx + DtF.us], r8
    mov ecx, 0x88888889         ; 2**37 / 60, rounded up
    mov eax, edx
    imul rax, rcx
    shr rax, 37                 ; rax = minutes
    imul r8d, eax, 60
    sub edx, r8d
    mov [rbx + DtF.second], rdx
    mov edx, eax
    imul rax, rcx
    shr rax, 37                 ; rax = hours
    mov [rbx + DtF.hour], rax
    imul eax, eax, 60
    sub edx, eax
    mov [rbx + DtF.minute], rdx
    mov qword [rbx + DtF.fold], 0
    ; Every month has the first 28 days.
    test r12, r12
    jz .ok
    mov rax, r12
    add rax, [rbx + DtF.day]
    lea rcx, [rax - 1]
    cmp rcx, 28
    jae .other_month
    mov [rbx + DtF.day], rax
.ok:
    xor eax, eax
.out:
    pop r12
    pop rbx
    leave
    ret
.other_month:
    mov edi, [rbx + DtF.year]
    mov esi, [rbx + DtF.month]
    mov edx, [rbx + DtF.day]
    call dt_ymd_to_ord
    lea rdi, [rax + r12]
    lea rcx, [rdi - 1]
    cmp rcx, DT_MAXORDINAL
    jae .range
    call dt_ord_to_ymd
    mov [rbx + DtF.year], rax
    mov [rbx + DtF.month], rcx
    mov [rbx + DtF.day], rdx
    jmp .ok
.range:
    SET_EXC exc_OverflowError_type, "date value out of range"
    mov rax, -1
    jmp .out
END_FUNC dt_shift_us

;; datetime_shift(rdi = a datetime, rsi = a timedelta, edx = 1 or -1) -> rax =
;;   the datetime that much later, in the same class
;; Fails: 0
DTS_F     equ 72
DTS_FRAME equ 72                ; + 1 push = 80, 16-aligned
DEF_FUNC datetime_shift, DTS_FRAME
    push rbx
    mov rbx, rdi
    movsxd rcx, edx
    mov r8, [rsi + PyDelta.days]
    imul r8, rcx
    imul rdx, [rsi + PyDelta.seconds], 1000000
    add rdx, [rsi + PyDelta.microseconds]
    imul rdx, rcx
    mov rsi, r8
    lea rcx, [rbp - DTS_F]
    call dt_shift_us
    ERR_M1 .fail
    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rbp - DTS_F]
    mov edx, DT_BOTH
    call dt_make_like           ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC datetime_shift

;; datetime_add(rdi, rsi = Values) -> rax = the datetime a timedelta later
;; Fails: 0?
DEF_FUNC_LOCAL datetime_add
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    lea rsi, [rel datetime_type]
    call dt_type_is
    test eax, eax
    jnz .ordered
    xchg rbx, r12
    mov rdi, rbx
    lea rsi, [rel datetime_type]
    call dt_type_is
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
    call datetime_shift         ; err: 0 is the answer then
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC datetime_add

;; datetime_subtract(rdi, rsi = Values) -> rax = a datetime less a timedelta, or
;;   the timedelta between two datetimes
;; Fails: 0?
DEF_FUNC_LOCAL datetime_subtract
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    lea rsi, [rel datetime_type]
    call dt_type_is
    test eax, eax
    jz .out
    mov rdi, r12
    lea rsi, [rel datetime_type]
    call dt_type_is
    test eax, eax
    jnz .datetimes
    mov rdi, r12
    lea rsi, [rel timedelta_type]
    call dt_type_is
    test eax, eax
    jz .out
    mov rdi, rbx
    mov rsi, r12
    mov edx, -1
    call datetime_shift         ; err: 0 is the answer then
.out:
    pop r12
    pop rbx
    leave
    ret
.datetimes:
    mov rdi, rbx
    mov rsi, r12
    pop r12
    pop rbx
    leave
    jmp datetime_between
END_FUNC datetime_subtract

;; datetime_between(rdi, rsi = datetimes) -> rax = the first less the second, a
;;   timedelta
;; Fails: 0
DBW_OFF1  equ 8
DBW_DIFF  equ 16
DBW_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL datetime_between, DBW_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov qword [rbp - DBW_DIFF], 0
    mov rax, [rdi + PyDt.tzinfo]
    cmp rax, [rsi + PyDt.tzinfo]
    je .alike
    call dt_offset
    ERR_NULL .out
    mov [rbp - DBW_OFF1], rax
    mov rdi, r12
    call dt_offset
    ERR_NULL .drop
    mov rdi, [rbp - DBW_OFF1]
    IS_NONE rdi
    je .naive
    IS_NONE rax
    je .mixed
    push rax
    push rax
    mov rdi, rax
    call dt_delta_us
    mov [rbp - DBW_DIFF], rax
    mov rdi, [rbp - DBW_OFF1]
    call dt_delta_us
    sub [rbp - DBW_DIFF], rax   ; by how much the second is further east
    pop rdi
    pop rdi
    call obj_decref
    mov rdi, [rbp - DBW_OFF1]
    call obj_decref
    jmp .alike
.naive:
    IS_NONE rax
    jne .mixed_second
.alike:
    mov rdi, rbx
    call dt_total_us
    add [rbp - DBW_DIFF], rax
    mov rdi, r12
    call dt_total_us
    mov rcx, [rbp - DBW_DIFF]
    sub rcx, rax
    lea rdi, [rel timedelta_type]
    xor esi, esi
    xor edx, edx
    call delta_make             ; err: no two datetimes are too far apart
.out:
    pop r12
    pop rbx
    leave
    ret
.mixed_second:
    mov rdi, rax
.mixed:
    call obj_decref             ; the one that is not None
    SET_EXC exc_TypeError_type, "can't subtract offset-naive and offset-aware datetimes"
    RET_NULL
    jmp .out
.drop:
    mov rdi, [rbp - DBW_OFF1]
    call obj_decref
    RET_NULL
    jmp .out
END_FUNC datetime_between

;; datetime_richcompare(rdi = a datetime, rsi = Value, edx = PY_*) -> rax = bool
;; Fails: 0?
DRI_FRAME equ 8                 ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL datetime_richcompare, DRI_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    mov rdi, rsi
    lea rsi, [rel datetime_type]
    call dt_type_is
    test eax, eax
    jz .other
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
.other:
    mov rdi, r12
    lea rsi, [rel date_type]
    call dt_type_is
    test eax, eax
    jz .out
    ; A plain date is never equal to one and never in order with it; left to
    ; date's own comparison it would be, by the date part.
    lea rax, [rel bool_false]
    cmp r13d, PY_EQ
    je .out
    lea rax, [rel bool_true]
    cmp r13d, PY_NE
    je .out
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "can't compare %T to %T"
    mov rdx, rbx
    mov rcx, r12
    call exc_format
    RET_NULL
    jmp .out
END_FUNC datetime_richcompare

;; ############################################################################
;;                       TEXT
;; ############################################################################

;; datetime_repr(rdi = a datetime) -> rax = str
;; Fails: 0
DRR_TYPE  equ 80                ; the arguments of the format: the type, then
DRR_F     equ 72                ; the numbers of a DtF
DRR_FRAME equ 88                ; + 1 push = 96, 16-aligned
DEF_FUNC_LOCAL datetime_repr, DRR_FRAME
    push rbx
    mov rbx, rdi
    mov rax, [rdi + PyObject.ob_type]
    mov [rbp - DRR_TYPE], rax
    lea rsi, [rbp - DRR_F]
    call dt_load
    CSTRING rdi, "%N(%d, %d, %d, %d, %d, %d, %d"
    cmp qword [rbp - DRR_F + DtF.us], 0
    jne .format
    CSTRING rdi, "%N(%d, %d, %d, %d, %d, %d"
    cmp qword [rbp - DRR_F + DtF.second], 0
    jne .format
    CSTRING rdi, "%N(%d, %d, %d, %d, %d"
.format:
    lea rsi, [rbp - DRR_TYPE]
    call str_vformat
    ERR_NULL .out
    mov rdi, rax
    mov rsi, [rbx + PyDt.tzinfo]
    movzx edx, byte [rbx + PyDt.fold]
    mov ecx, 1
    call dt_repr_end            ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
END_FUNC datetime_repr

;; datetime_str(rdi = a datetime) -> rax = self.isoformat(" ")
;; Fails: 0
DSS_SPACE equ 8
DSS_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL datetime_str, DSS_FRAME
    push rbx
    mov rbx, rdi
    CSTRING rdi, " "
    mov esi, 1
    call str_new
    mov [rbp - DSS_SPACE], rax
    mov rdi, rbx
    mov esi, DTN_isoformat
    lea rdx, [rbp - DSS_SPACE]
    mov ecx, 1
    call dt_call_method         ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, [rbp - DSS_SPACE]
    DECREF_V rdi, rcx
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC datetime_str

;; datetime_isoformat(rdi = args, rsi = how many) -> rax = str
;; Fails: 0
DIO_SLOTS equ 16
DIO_F     equ 88
DIO_BUF   equ 152
DIO_FRAME equ 152               ; + 1 push = 160, 16-aligned
DEF_FUNC_LOCAL datetime_isoformat, DIO_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rel datetime_iso_spec]
    lea rcx, [rbp - DIO_SLOTS]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - DIO_SLOTS]
    test rdi, rdi
    jz .sep_ok
    lea rsi, [rel str_type]
    call dt_type_is
    test eax, eax
    jz .bad_sep
    mov rdi, [rbp - DIO_SLOTS]
    cmp qword [rdi + PyStrObject.ob_length], 1
    jne .bad_sep
.sep_ok:
    mov rdx, [rbp - DIO_SLOTS + 8]
    test rdx, rdx
    jz .spec
    CSTRING rdi, "isoformat"
    mov esi, 2
    call dt_need_str
    ERR_M1 .fail
.spec:
    mov rdi, [rbp - DIO_SLOTS + 8]
    call dt_timespec
    ERR_M1 .fail
    mov [rbp - DIO_SLOTS + 8], rax
    mov rdi, rbx
    lea rsi, [rbp - DIO_F]
    call dt_load
    lea rdi, [rbp - DIO_BUF]
    lea rsi, [rbp - DIO_F]
    call dt_put_date
    mov rdx, [rbp - DIO_SLOTS]
    mov eax, 'T'
    mov ecx, 1
    test rdx, rdx
    jz .separate
    mov eax, [rdx + PyStrObject.data]
    mov ecx, [rdx + PyStrObject.ob_size]
.separate:
    mov [rdi], eax
    add rdi, rcx
    lea rsi, [rbp - DIO_F]
    mov edx, [rbp - DIO_SLOTS + 8]
    call dt_put_time
    mov esi, ':'
    mov rdx, [rbx + PyDt.tzinfo]
    mov rcx, rbx
    call dt_put_offset
    ERR_NULL .fail
    lea rdi, [rbp - DIO_BUF]
    mov rsi, rax
    sub rsi, rdi
    call str_new
.out:
    pop rbx
    leave
    ret
.bad_sep:
    CSTRING rdi, "isoformat"
    mov esi, 1
    CSTRING rdx, "a unicode character"
    mov rcx, [rbp - DIO_SLOTS]
    call dt_bad_arg
.fail:
    RET_NULL
    jmp .out
END_FUNC datetime_isoformat

;; ############################################################################
;;                       METHODS
;; ############################################################################

;; datetime_replace(rdi = args, rsi = how many) -> rax = the datetime with some
;;   fields changed
;; Fails: 0
DRP_SLOTS equ 72
DRP_F     equ 144
DRP_FRAME equ 152               ; + 1 push = 160, 16-aligned
DEF_FUNC_LOCAL datetime_replace, DRP_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rel datetime_replace_spec]
    lea rcx, [rbp - DRP_SLOTS]
    mov r8d, 7
    call dt_bind
    ERR_M1 .fail
    mov rdi, rbx
    lea rsi, [rbp - DRP_F]
    call dt_load
    lea rdi, [rbp - DRP_SLOTS]
    lea rsi, [rbp - DRP_F]
    call datetime_fields
    ERR_M1 .fail
    cmp qword [rbp - DRP_F + DtF.fold], 2
    jae .bad_fold
    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rbp - DRP_F]
    mov edx, DT_BOTH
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
END_FUNC datetime_replace

;; datetime_astimezone(rdi = args, rsi = how many) -> rax = the same moment in
;;   another zone
;; Fails: 0
DAZ_TZ    equ 8                 ; borrowed, or 0 for the local zone
DAZ_OWN   equ 16                ; self's own zone, or the new one; owned
DAZ_OFF   equ 24
DAZ_F     equ 96
DAZ_UTC   equ 104
DAZ_FRAME equ 104               ; + 1 push = 112, 16-aligned
DEF_FUNC_LOCAL datetime_astimezone, DAZ_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rel datetime_astz_spec]
    lea rcx, [rbp - DAZ_TZ]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - DAZ_TZ]
    call dt_check_tz
    ERR_M1 .fail
    mov rax, [rbp - DAZ_TZ]
    IS_NONE rax
    jne .asked
    mov qword [rbp - DAZ_TZ], 0
.asked:
    mov rax, [rbx + PyDt.tzinfo]
    test rax, rax
    jz .naive
    INCREF_OBJ rax, rcx
    jmp .own_zone
.naive:
    mov rdi, rbx
    call dt_zone_of_local
    ERR_NULL .fail
.own_zone:
    mov [rbp - DAZ_OWN], rax
    cmp rax, [rbp - DAZ_TZ]
    je .same
    mov rdi, rax
    mov esi, DTN_utcoffset
    mov rdx, rbx
    call dt_tz_ask              ; err: looked at once the zone is released
    mov rdi, [rbp - DAZ_OWN]
    mov [rbp - DAZ_OFF], rax
    call obj_decref
    mov rdi, [rbp - DAZ_OFF]
    test rdi, rdi
    jz .fail
    IS_NONE rdi
    je .naive
    call dt_delta_us
    mov rdi, [rbp - DAZ_OFF]
    mov [rbp - DAZ_OFF], rax
    call obj_decref
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    sub rdx, [rbp - DAZ_OFF]
    lea rcx, [rbp - DAZ_F]
    call dt_shift_us
    ERR_M1 .fail
    mov rdi, [rbp - DAZ_TZ]
    test rdi, rdi
    jz .local
    INCREF_OBJ rdi, rcx
    jmp .have_zone
.local:
    lea rdi, [rbp - DAZ_F]
    call dt_seconds             ; err: dt_shift_us's year is in range
    mov rcx, DT_EPOCH_SECONDS
    sub rax, rcx
    mov rdi, rax
    call dt_local_zone
    ERR_NULL .fail
    mov rdi, rax
.have_zone:
    mov [rbp - DAZ_OWN], rdi
    mov [rbp - DAZ_F + DtF.tz], rdi
    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rbp - DAZ_F]
    mov edx, DT_BOTH
    call dt_make_like           ; err: looked at just below
    xor ebx, ebx
    test rax, rax
    jz .release
    mov [rbp - DAZ_UTC], rax
    mov rdi, [rbp - DAZ_OWN]
    mov esi, DTN_fromutc
    lea rdx, [rbp - DAZ_UTC]
    mov ecx, 1
    call dt_call_method         ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, [rbp - DAZ_UTC]
    DECREF_V rdi, rcx
.release:
    mov rdi, [rbp - DAZ_OWN]
    call obj_decref
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
.same:
    mov rdi, rax
    call obj_decref
    mov rax, rbx
    INCREF_OBJ rax, rcx
    jmp .out
.fail:
    RET_NULL
    jmp .out
END_FUNC datetime_astimezone

;; datetime_timetuple(rdi = args) -> rax = a time.struct_time
;; Fails: 0
DTP_F     equ 72
DTP_FRAME equ 72                ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL datetime_timetuple, DTP_FRAME
    push rbx
    mov rbx, [rdi]
    mov rdi, rbx
    lea rsi, [rbp - DTP_F]
    call dt_load
    mov rdi, [rbx + PyDt.tzinfo]
    mov esi, DTN_dst
    mov rdx, rbx
    call dt_tz_ask
    ERR_NULL .out
    mov ebx, -1
    IS_NONE rax
    je .told
    mov rcx, [rax + PyDelta.days]
    or rcx, [rax + PyDelta.seconds]
    or rcx, [rax + PyDelta.microseconds]
    xor ebx, ebx
    test rcx, rcx
    setnz bl
    mov rdi, rax
    call obj_decref
.told:
    lea rdi, [rbp - DTP_F]
    mov esi, ebx
    call dt_struct_time         ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
END_FUNC datetime_timetuple

;; datetime_utctimetuple(rdi = args) -> rax = a time.struct_time in UTC
;; Fails: 0
DUT_F     equ 72
DUT_FRAME equ 72                ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL datetime_utctimetuple, DUT_FRAME
    push rbx
    mov rbx, [rdi]
    mov rdi, rbx
    lea rsi, [rbp - DUT_F]
    call dt_load
    mov rdi, rbx
    call dt_offset
    ERR_NULL .out
    IS_NONE rax
    je .shifted
    push rax
    push rax
    mov rdi, rax
    call dt_delta_us
    xor edx, edx
    sub rdx, rax
    mov rdi, rbx
    xor esi, esi
    lea rcx, [rbp - DUT_F]
    call dt_shift_us            ; err: looked at once the offset is released
    pop rdi
    pop rcx
    mov rbx, rax
    call obj_decref
    test rbx, rbx
    js .fail
.shifted:
    lea rdi, [rbp - DUT_F]
    xor esi, esi
    call dt_struct_time         ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC datetime_utctimetuple

;; datetime_timestamp(rdi = args) -> rax = a float
;; Fails: 0
DTI_F     equ 72
DTI_FRAME equ 72                ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL datetime_timestamp, DTI_FRAME
    push rbx
    mov rbx, [rdi]
    cmp qword [rbx + PyDt.tzinfo], 0
    je .naive
    mov rdi, rbx
    call dt_offset
    ERR_NULL .out
    IS_NONE rax
    je .mixed
    push rax
    push rax
    mov rdi, rax
    call dt_delta_us
    pop rdi
    pop rcx
    push rax
    push rax
    call obj_decref
    mov rdi, rbx
    call dt_total_us
    pop rcx
    pop rcx
    sub rax, rcx
    mov rcx, DT_EPOCH_SECONDS * 1000000
    sub rax, rcx
    mov rdi, rax
    call val_from_i64
    mov rbx, rax
    mov rdi, rax
    mov rsi, V_INT(1000000)
    call int_true_divide        ; err: an int by a nonzero int
    mov rdi, rbx
    mov rbx, rax
    DECREF_V rdi, rcx
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
.naive:
    mov rdi, rbx
    lea rsi, [rbp - DTI_F]
    call dt_load
    lea rdi, [rbp - DTI_F]
    call dt_seconds             ; err: a datetime's year is in range
    mov rdi, rax
    mov esi, [rbp - DTI_F + DtF.fold]
    call dt_to_utc              ; err: rdx is negative then
    test rdx, rdx
    js .fail
    mov rcx, DT_EPOCH_SECONDS
    sub rax, rcx
    cvtsi2sd xmm0, rax
    cvtsi2sd xmm1, qword [rbp - DTI_F + DtF.us]
    divsd xmm1, [rel datetime_f_million]
    addsd xmm0, xmm1
    call float_from_f64
    jmp .out
.mixed:
    SET_EXC exc_TypeError_type, "can't subtract offset-naive and offset-aware datetimes"
.fail:
    RET_NULL
    jmp .out
END_FUNC datetime_timestamp

;; datetime_part(rdi = args, rsi = a type, edx = the half it has, ecx = 1 to
;;               keep the tzinfo) -> rax = that half of self
DPT_F     equ 72
DPT_TYPE  equ 80
DPT_FRAME equ 80                ; + 0 pushes = 80, 16-aligned
DEF_FUNC_LOCAL datetime_part, DPT_FRAME
    mov [rbp - DPT_TYPE], rsi
    mov rdi, [rdi]
    lea rsi, [rbp - DPT_F]
    mov r8d, ecx
    call dt_load
    test r8d, r8d
    jnz .make
    mov qword [rbp - DPT_F + DtF.tz], 0
.make:
    mov rdi, [rbp - DPT_TYPE]
    lea rsi, [rbp - DPT_F]
    call dt_make                ; err: a datetime's own fields are in range
    leave
    ret
END_FUNC datetime_part

;; datetime_date(rdi = args) -> rax = its date
DEF_FUNC_BARE_LOCAL datetime_date
    lea rsi, [rel date_type]
    mov edx, DT_DATE
    xor ecx, ecx
    jmp datetime_part
END_FUNC datetime_date

;; datetime_time(rdi = args) -> rax = its time, naive
DEF_FUNC_BARE_LOCAL datetime_time
    lea rsi, [rel dtime_type]
    mov edx, DT_TIME
    xor ecx, ecx
    jmp datetime_part
END_FUNC datetime_time

;; datetime_timetz(rdi = args) -> rax = its time with its tzinfo
DEF_FUNC_BARE_LOCAL datetime_timetz
    lea rsi, [rel dtime_type]
    mov edx, DT_TIME
    mov ecx, 1
    jmp datetime_part
END_FUNC datetime_timetz

;; datetime_init_type() -> nothing; fills in the type's dict
DEF_FUNC datetime_init_type, 8          ; + 1 push = 16, 16-aligned
    push rbx
    call dict_new
    mov rbx, rax
    mov rdi, rax
    lea rsi, [rel datetime_new]
    call add_new_staticmethod
    ADD_CLASSMETHOD_NK datetime_n_now, datetime_now, 1
    ADD_CLASSMETHOD_N datetime_n_utcnow, datetime_utcnow, 1, 1
    ADD_CLASSMETHOD_NK datetime_n_fromtimestamp, datetime_fromtimestamp, 1
    ADD_CLASSMETHOD_N datetime_n_utcfromtimestamp, datetime_utcfromtimestamp, 1, -1
    ADD_CLASSMETHOD_N datetime_n_strptime, datetime_strptime, 1, -1
    ADD_CLASSMETHOD_NK datetime_n_combine, datetime_combine, 1
    ADD_CLASSMETHOD_N datetime_n_fromisoformat, datetime_fromisoformat, 2, 2
    ADD_FN_N datetime_n_date, datetime_date, 1, 1
    ADD_FN_N datetime_n_time, datetime_time, 1, 1
    ADD_FN_N datetime_n_timetz, datetime_timetz, 1, 1
    ADD_FN_N datetime_n_ctime, date_ctime, 1, 1
    ADD_FN_N datetime_n_timetuple, datetime_timetuple, 1, 1
    ADD_FN_N datetime_n_timestamp, datetime_timestamp, 1, 1
    ADD_FN_N datetime_n_utctimetuple, datetime_utctimetuple, 1, 1
    ADD_FN_NK datetime_n_isoformat, datetime_isoformat, 1, -1
    ADD_FN_NK datetime_n_replace, datetime_replace, 1, -1
    ADD_FN_NK datetime_n_astimezone, datetime_astimezone, 1, -1
    call time_shared_init
    DT_COMMON_DUNDERS datetime
    ADD_FN_N mn___getattribute__, object_method_getattribute, 2, 2
    ADD_DUNDER mn___add__, datetime_method_add, 2
    ADD_DUNDER mn___radd__, datetime_method_radd, 2
    ADD_DUNDER mn___sub__, datetime_method_sub, 2
    ADD_DUNDER mn___rsub__, datetime_method_rsub, 2
    CSTRING rdi, "__doc__"
    lea rsi, [rel datetime_doc]
    mov rdx, rbx
    call core_publish_str
    lea rdi, [rel datetime_type]
    lea rsi, [rel date_min]
    mov edx, DT_BOTH
    call dt_make                ; err: in range
    DT_CONST "min"
    lea rdi, [rel datetime_type]
    lea rsi, [rel date_max]
    mov edx, DT_BOTH
    call dt_make                ; err: in range
    DT_CONST "max"
    lea rdi, [rel timedelta_type]
    xor esi, esi
    xor edx, edx
    mov ecx, 1
    call delta_make             ; err: in range
    DT_CONST "resolution"
    lea rdi, [rel datetime_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
    pop rbx
    leave
    ret
END_FUNC datetime_init_type

section .rodata
CLINIC_SPEC datetime_spec, "", 0, 3, 8, 8, "year", "month", "day", "hour", "minute", "second", "microsecond", "tzinfo", "fold"
CLINIC_SPEC datetime_replace_spec, "replace", 0, 0, 8, 8, "year", "month", "day", "hour", "minute", "second", "microsecond", "tzinfo", "fold"
CLINIC_SPEC datetime_now_spec, "now", 0, 0, 1, 1, "tz"
CLINIC_SPEC datetime_from_spec, "fromtimestamp", 0, 1, 2, 2, "timestamp", "tz"
CLINIC_SPEC datetime_combine_spec, "combine", 0, 2, 3, 3, "date", "time", "tzinfo"
CLINIC_SPEC datetime_iso_spec, "isoformat", 0, 0, 2, 2, "sep", "timespec"
CLINIC_SPEC datetime_astz_spec, "astimezone", 0, 0, 1, 1, "tz"
align 8
datetime_f_million: dq 1000000.0
datetime_doc:
    db "datetime(year, month, day[, hour[, minute[, second[, microsecond[,tzinfo]]]]])", 10, 10
    db "The year, month and day arguments are required. tzinfo may be None, or an", 10
    db "instance of a tzinfo subclass. The remaining arguments may be ints.", 10, 0
datetime_tp_name:  db "datetime.datetime", 0
datetime_n_now:    db "now", 0
datetime_n_utcnow: db "utcnow", 0
datetime_n_fromtimestamp: db "fromtimestamp", 0
datetime_n_utcfromtimestamp: db "utcfromtimestamp", 0
datetime_n_strptime: db "strptime", 0
datetime_n_combine: db "combine", 0
datetime_n_fromisoformat: db "fromisoformat", 0
datetime_n_date:   db "date", 0
datetime_n_time:   db "time", 0
datetime_n_timetz: db "timetz", 0
datetime_n_ctime:  db "ctime", 0
datetime_n_timetuple: db "timetuple", 0
datetime_n_timestamp: db "timestamp", 0
datetime_n_utctimetuple: db "utctimetuple", 0
datetime_n_isoformat: db "isoformat", 0
datetime_n_replace: db "replace", 0
datetime_n_astimezone: db "astimezone", 0

section .data
align 8
datetime_numbers:
istruc PyNumberMethods
    at PyNumberMethods.nb_add,      dq datetime_add
    at PyNumberMethods.nb_subtract, dq datetime_subtract
iend

DT_TYPE datetime_type, datetime_tp_name, PyDt_size, dt_dealloc, datetime_repr, datetime_str, dt_hash, datetime_richcompare, datetime_construct, datetime_numbers, date_type, TYPE_FLAG_BASETYPE | TYPE_FLAG_OWN_FORMAT, dt_traverse, dt_clear
