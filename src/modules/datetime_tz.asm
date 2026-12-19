; datetime_tz.asm - datetime.tzinfo, the class time zones derive from, and
; datetime.timezone, the one with a fixed offset.

%include "macros.inc"
%include "object.inc"
%include "methodinit.inc"
%include "clinic.inc"
%include "datetime.inc"

extern add_new_staticmethod
extern builtin_sub_alloc
extern clinic_bind
extern core_publish
extern core_publish_str
extern datetime_shift
extern datetime_type
extern delta_make
extern dict_new
extern dt_bad_arg
extern dt_call_method
extern dt_names
extern dt_need_str
extern dt_put_delta
extern dt_tz_ask
extern dt_type_is
extern dt_within_day
extern exc_NotImplementedError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_format
extern gc_dealloc
extern gc_visit_subclass
extern instance_setattr
extern mn___reduce__
extern new_check_class
extern obj_call_n
extern obj_decref
extern obj_getattr_opt
extern obj_hash
extern str_from_cstr_heap
extern str_new
extern str_vformat
extern timedelta_type
extern tuple_new
extern type_stamp_methods
extern type_type

section .text

;; ############################################################################
;;                       TZINFO
;; ############################################################################

;; tzinfo_construct(rdi = type) -> rax = an instance; arguments are for whoever
;;   derives from it
DEF_FUNC_LOCAL tzinfo_construct
    mov qword [gs:ThreadState.kw_names_pending], 0
    call builtin_sub_alloc
    leave
    ret
END_FUNC tzinfo_construct

;; tzinfo_new(rdi = args, rsi = how many) -> rax = tzinfo.__new__()'s answer
;; Fails: 0
DEF_FUNC_LOCAL tzinfo_new
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel tzinfo_type]
    call new_check_class
    ERR_NULL .fail
    mov rdi, rax
    call tzinfo_construct
    leave
    ret
.fail:
    mov qword [gs:ThreadState.kw_names_pending], 0
    leave
    ret
END_FUNC tzinfo_new

;; TZINFO_MUST name, "name" -- a method a subclass has to provide
%macro TZINFO_MUST 2
DEF_FUNC_LOCAL %1
    lea rdi, [rel exc_NotImplementedError_type]
    CSTRING rsi, "a tzinfo subclass must implement %s()"
    CSTRING rdx, %2
    call exc_format
    RET_NULL
    leave
    ret
END_FUNC %1
%endmacro
;; tzinfo_tzname() -> rax = 0, with NotImplementedError
TZINFO_MUST tzinfo_tzname, "tzname"
;; tzinfo_utcoffset() -> rax = 0, with NotImplementedError
TZINFO_MUST tzinfo_utcoffset, "utcoffset"
;; tzinfo_dst() -> rax = 0, with NotImplementedError
TZINFO_MUST tzinfo_dst, "dst"

;; tz_own_datetime(rdi = a tzinfo, rsi = Value) -> rax = 0 for a datetime that
;;   is in that zone
;; Fails: -1
DEF_FUNC_LOCAL tz_own_datetime
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rsi
    lea rsi, [rel datetime_type]
    call dt_type_is
    test eax, eax
    jz .not_datetime
    cmp [r12 + PyDt.tzinfo], rbx
    jne .not_self
    xor eax, eax
.out:
    pop r12
    pop rbx
    leave
    ret
.not_datetime:
    FAIL exc_TypeError_type, "fromutc: argument must be a datetime", .fail
.not_self:
    SET_EXC exc_ValueError_type, "fromutc: dt.tzinfo is not self"
.fail:
    mov rax, -1
    jmp .out
END_FUNC tz_own_datetime

;; tzinfo_fromutc(rdi = args) -> rax = the local time of a datetime in UTC
;; Fails: 0
TFU_OFF   equ 8                 ; each owned, or 0
TFU_DST   equ 16
TFU_STD   equ 24
TFU_RES   equ 32
TFU_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL tzinfo_fromutc, TFU_FRAME
    push rbx
    push r12
    xor eax, eax
    mov [rbp - TFU_OFF], rax
    mov [rbp - TFU_DST], rax
    mov [rbp - TFU_STD], rax
    mov [rbp - TFU_RES], rax
    mov rbx, [rdi]
    mov r12, [rdi + ARG1]
    mov rdi, rbx
    mov rsi, r12
    call tz_own_datetime
    ERR_M1 .fail
    mov rdi, rbx
    mov esi, DTN_utcoffset
    mov rdx, r12
    call dt_tz_ask
    ERR_NULL .fail
    mov [rbp - TFU_OFF], rax
    IS_NONE rax
    je .no_offset
    mov rdi, rbx
    mov esi, DTN_dst
    mov rdx, r12
    call dt_tz_ask
    ERR_NULL .fail
    mov [rbp - TFU_DST], rax
    IS_NONE rax
    je .no_dst
    ; First by the standard offset, then by the DST in force there.
    mov rdi, [rbp - TFU_OFF]
    mov rsi, [rdi + PyDelta.days]
    sub rsi, [rax + PyDelta.days]
    mov rdx, [rdi + PyDelta.seconds]
    sub rdx, [rax + PyDelta.seconds]
    mov rcx, [rdi + PyDelta.microseconds]
    sub rcx, [rax + PyDelta.microseconds]
    lea rdi, [rel timedelta_type]
    call delta_make
    ERR_NULL .fail
    mov [rbp - TFU_STD], rax
    mov rdi, r12
    mov rsi, rax
    mov edx, 1
    call datetime_shift
    ERR_NULL .fail
    mov [rbp - TFU_RES], rax
    mov rdi, rbx
    mov esi, DTN_dst
    mov rdx, rax
    call dt_tz_ask
    ERR_NULL .fail
    xchg rax, [rbp - TFU_DST]
    mov rdi, rax
    call obj_decref
    mov rsi, [rbp - TFU_DST]
    IS_NONE rsi
    je .inconsistent
    mov rax, [rsi + PyDelta.days]
    or rax, [rsi + PyDelta.seconds]
    or rax, [rsi + PyDelta.microseconds]
    jz .take
    mov rdi, [rbp - TFU_RES]
    mov edx, 1
    call datetime_shift         ; err: 0 is the answer then
    jmp .release
.take:
    xor eax, eax
    xchg rax, [rbp - TFU_RES]
.release:
    mov rbx, rax
    xor r12d, r12d
.drop:
    mov rdi, [rbp - TFU_RES + r12*8]
    XDECREF_V rdi, rcx
    inc r12d
    cmp r12d, 4
    jb .drop
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.no_offset:
    FAIL exc_ValueError_type, "fromutc: non-None utcoffset() result required", .fail
.no_dst:
    FAIL exc_ValueError_type, "fromutc: non-None dst() result required", .fail
.inconsistent:
    SET_EXC exc_ValueError_type, "fromutc: tz.dst() gave inconsistent results; cannot convert"
.fail:
    RET_NULL
    jmp .release
END_FUNC tzinfo_fromutc

;; tzinfo_reduce(rdi = args) -> rax = (type, self.__getinitargs__() or (),
;;   self.__getstate__())
;; Fails: 0
TRD_ARGS  equ 8
TRD_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL tzinfo_reduce, TRD_FRAME
    push rbx
    mov rbx, [rdi]
    mov rdi, rbx
    mov rsi, [rel dt_names + DTN___getinitargs__*8]
    call obj_getattr_opt        ; err: told from a missing one below
    test rax, rax
    jz .maybe_none
    mov [rbp - TRD_ARGS], rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call obj_call_n             ; err: looked at once the method is released
    mov rdi, [rbp - TRD_ARGS]
    mov [rbp - TRD_ARGS], rax
    DECREF_V rdi, rcx
    cmp qword [rbp - TRD_ARGS], 0
    je .fail
    jmp .state
.maybe_none:
    ERR_PENDING .fail
    xor edi, edi
    call tuple_new
    mov [rbp - TRD_ARGS], rax
.state:
    mov rdi, rbx
    mov esi, DTN___getstate__
    xor edx, edx
    xor ecx, ecx
    call dt_call_method
    ERR_NULL .drop
    push rax
    push rax
    mov edi, 3
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    pop rdx
    pop rdx
    mov [rcx + 16], rdx
    mov rdx, [rbp - TRD_ARGS]
    mov [rcx + 8], rdx
    mov rdx, [rbx + PyObject.ob_type]
    INCREF_OBJ rdx, rsi
    mov [rcx], rdx
.out:
    pop rbx
    leave
    ret
.drop:
    mov rdi, [rbp - TRD_ARGS]
    DECREF_V rdi, rcx
.fail:
    RET_NULL
    jmp .out
END_FUNC tzinfo_reduce

;; tzinfo_traverse(rdi = an instance of a subclass, r14 = visit) -> eax = 0
DEF_FUNC_LOCAL tzinfo_traverse
    mov esi, PyObject_size
    call gc_visit_subclass
    xor eax, eax
    leave
    ret
END_FUNC tzinfo_traverse

;; tzinfo_clear(rdi = self) -> eax = 0; there is nothing to let go of
;; ABI: leaf
DEF_FUNC_BARE_LOCAL tzinfo_clear
    xor eax, eax
    ret
END_FUNC tzinfo_clear

;; tzinfo_init_type() -> nothing; fills in the type's dict
DEF_FUNC tzinfo_init_type, 8            ; + 1 push = 16, 16-aligned
    push rbx
    call dict_new
    mov rbx, rax
    mov rdi, rax
    lea rsi, [rel tzinfo_new]
    call add_new_staticmethod
    ADD_FN_N tz_n_tzname, tzinfo_tzname, 2, 2
    ADD_FN_N tz_n_utcoffset, tzinfo_utcoffset, 2, 2
    ADD_FN_N tz_n_dst, tzinfo_dst, 2, 2
    ADD_FN_N tz_n_fromutc, tzinfo_fromutc, 2, 2
    ADD_FN_N mn___reduce__, tzinfo_reduce, 1, 1
    ADD_FN_N mn___getattribute__, object_method_getattribute, 2, 2
    CSTRING rdi, "__doc__"
    CSTRING rsi, "Abstract base class for time zone info objects."
    mov rdx, rbx
    call core_publish_str
    lea rdi, [rel tzinfo_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
    pop rbx
    leave
    ret
END_FUNC tzinfo_init_type

;; ############################################################################
;;                       TIMEZONE
;; ############################################################################

;; timezone_new_checked(rdi = a timedelta, rsi = a str or 0) -> rax = a
;;   timezone, the one for UTC if it is that
;; Fails: 0
DEF_FUNC timezone_new_checked
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    test rsi, rsi
    jnz .named
    mov rax, [rdi + PyDelta.days]
    or rax, [rdi + PyDelta.seconds]
    or rax, [rdi + PyDelta.microseconds]
    jnz .named
    mov rax, [rel timezone_utc]
    test rax, rax
    jz .make                    ; this is the one being made
    INCREF_OBJ rax, rcx
    jmp .out
.named:
    call dt_within_day
    test eax, eax
    jz .range
.make:
    lea rdi, [rel timezone_type]
    call builtin_sub_alloc
    INCREF_OBJ rbx, rcx
    mov [rax + PyTimeZone.offset], rbx
    test r12, r12
    jz .out
    INCREF_OBJ r12, rcx
    mov [rax + PyTimeZone.name], r12
.out:
    pop r12
    pop rbx
    leave
    ret
.range:
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "offset must be a timedelta strictly between -timedelta(hours=24) and timedelta(hours=24), not %R."
    mov rdx, rbx
    call exc_format
    RET_NULL
    jmp .out
END_FUNC timezone_new_checked

;; timezone_construct(rdi = type, rsi = arguments, rdx = how many) -> rax = a
;;   timezone
;; Fails: 0
TCO_SLOTS equ 16
TCO_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL timezone_construct, TCO_FRAME
    mov rdi, rsi
    mov rsi, rdx
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .bind
    cmp rsi, 2
    ja .bind
    sub rdx, [rax + PyTupleObject.ob_size]
    jz .bind
    mov rax, [rdi]              ; converted before the keywords are looked at
    mov [rbp - TCO_SLOTS], rax
    push rdi
    push rsi
    mov rdi, rax
    lea rsi, [rel timedelta_type]
    call dt_type_is
    pop rsi
    pop rdi
    test eax, eax
    jz .bad_offset
.bind:
    lea rdx, [rel timezone_spec]
    lea rcx, [rbp - TCO_SLOTS]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - TCO_SLOTS]
    lea rsi, [rel timedelta_type]
    call dt_type_is
    test eax, eax
    jz .bad_offset
    mov rdx, [rbp - TCO_SLOTS + 8]
    test rdx, rdx
    jz .ok
    CSTRING rdi, "timezone"
    mov esi, 2
    call dt_need_str
    ERR_M1 .fail
.ok:
    mov rdi, [rbp - TCO_SLOTS]
    mov rsi, [rbp - TCO_SLOTS + 8]
    call timezone_new_checked   ; err: 0 is the answer then
    leave
    ret
.bad_offset:
    CSTRING rdi, "timezone"
    mov esi, 1
    CSTRING rdx, "datetime.timedelta"
    mov rcx, [rbp - TCO_SLOTS]
    call dt_bad_arg
    mov qword [gs:ThreadState.kw_names_pending], 0
.fail:
    RET_NULL
    leave
    ret
END_FUNC timezone_construct

;; timezone_new(rdi = args, rsi = how many) -> rax = timezone.__new__()'s answer
;; Fails: 0
DEF_FUNC_LOCAL timezone_new
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel timezone_type]
    call new_check_class
    ERR_NULL .out
    lea rsi, [rbx + ARG1]
    lea rdx, [r12 - 1]
    call timezone_construct     ; err: 0 is the answer then
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC timezone_new

;; timezone_dealloc(rdi = a timezone) -> nothing
DEF_FUNC_LOCAL timezone_dealloc, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyTimeZone.offset]
    XDECREF_V rdi, rcx
    mov rdi, [rbx + PyTimeZone.name]
    XDECREF_V rdi, rcx
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC timezone_dealloc

;; timezone_hash(rdi = a timezone) -> rax = its offset's
DEF_FUNC_BARE_LOCAL timezone_hash
    mov rdi, [rdi + PyTimeZone.offset]
    jmp obj_hash
END_FUNC timezone_hash

;; timezone_richcompare(rdi = a timezone, rsi = Value, edx = PY_*) -> rax = bool
;; Fails: 0?
TRC_FRAME equ 8                 ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL timezone_richcompare, TRC_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    xor eax, eax
    cmp edx, PY_EQ
    je .equality
    cmp edx, PY_NE
    jne .out
.equality:
    mov rdi, rsi
    lea rsi, [rel timezone_type]
    call dt_type_is
    test eax, eax
    jz .out
    mov rdi, [rbx + PyTimeZone.offset]
    mov rsi, [r12 + PyTimeZone.offset]
    mov edx, r13d
    lea rax, [rel timedelta_type]
    call [rax + PyTypeObject.tp_richcompare]
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC timezone_richcompare

;; timezone_repr(rdi = a timezone) -> rax = str
;; Fails: 0
TRP_ARGS  equ 32
TRP_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL timezone_repr, TRP_FRAME
    mov rax, [rdi + PyObject.ob_type]
    mov [rbp - TRP_ARGS], rax
    mov rax, [rdi + PyTimeZone.offset]
    mov [rbp - TRP_ARGS + 8], rax
    mov rax, [rdi + PyTimeZone.name]
    mov [rbp - TRP_ARGS + 16], rax
    mov rcx, rdi
    CSTRING rdi, "%N.utc"
    cmp rcx, [rel timezone_utc]
    je .format
    CSTRING rdi, "%N(%R)"
    test rax, rax
    jz .format
    CSTRING rdi, "%N(%R, %R)"
.format:
    lea rsi, [rbp - TRP_ARGS]
    call str_vformat            ; err: 0 is the answer then
    leave
    ret
END_FUNC timezone_repr

;; timezone_str(rdi = a timezone) -> rax = its name, or one like UTC+01:00
TST_BUF   equ 32
TST_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL timezone_str, TST_FRAME
    mov rax, [rdi + PyTimeZone.name]
    test rax, rax
    jnz .named
    mov dword [rbp - TST_BUF], 'UTC'
    mov rdi, [rdi + PyTimeZone.offset]
    lea rax, [rbp - TST_BUF + 3]
    mov rcx, [rdi + PyDelta.days]
    or rcx, [rdi + PyDelta.seconds]
    or rcx, [rdi + PyDelta.microseconds]
    jz .text
    mov rsi, rax
    mov edx, ':'
    call dt_put_delta
.text:
    lea rdi, [rbp - TST_BUF]
    mov rsi, rax
    sub rsi, rdi
    call str_new
    leave
    ret
.named:
    INCREF_OBJ rax, rcx
    leave
    ret
END_FUNC timezone_str

;; timezone_arg(rdi = args, rsi = the method's name) -> rax = 0 for a datetime
;;   or None
;; Fails: -1
TAR_FRAME equ 0                 ; + 2 pushes = 16, 16-aligned
DEF_FUNC_LOCAL timezone_arg, TAR_FRAME
    push rbx
    push r12
    mov rbx, [rdi + ARG1]
    mov r12, rsi
    IS_NONE rbx
    je .ok
    mov rdi, rbx
    lea rsi, [rel datetime_type]
    call dt_type_is
    test eax, eax
    jz .bad
.ok:
    xor eax, eax
.out:
    pop r12
    pop rbx
    leave
    ret
.bad:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "%s(dt) argument must be a datetime instance or None, not %T"
    mov rdx, r12
    mov rcx, rbx
    call exc_format
    mov rax, -1
    jmp .out
END_FUNC timezone_arg

;; timezone_tzname(rdi = args) -> rax = str
;; Fails: 0
DEF_FUNC_LOCAL timezone_tzname, 8       ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    CSTRING rsi, "tzname"
    call timezone_arg
    ERR_M1 .fail
    mov rdi, rbx
    call timezone_str
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC timezone_tzname

;; timezone_utcoffset(rdi = args) -> rax = its timedelta
;; Fails: 0
DEF_FUNC_LOCAL timezone_utcoffset, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    CSTRING rsi, "utcoffset"
    call timezone_arg
    ERR_M1 .fail
    mov rax, [rbx + PyTimeZone.offset]
    INCREF_OBJ rax, rcx
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC timezone_utcoffset

;; timezone_dst(rdi = args) -> rax = None
;; Fails: 0
DEF_FUNC_LOCAL timezone_dst
    CSTRING rsi, "dst"
    call timezone_arg
    ERR_M1 .fail
    LOAD_NONE rax
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC timezone_dst

;; timezone_fromutc(rdi = args) -> rax = the local time of a datetime in UTC
;; Fails: 0
DEF_FUNC_LOCAL timezone_fromutc, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call tz_own_datetime
    ERR_M1 .fail
    mov rsi, [rbx]
    mov rsi, [rsi + PyTimeZone.offset]
    mov rdi, [rbx + ARG1]
    mov edx, 1
    call datetime_shift         ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC timezone_fromutc

;; timezone_getinitargs(rdi = args) -> rax = (offset,) or (offset, name)
DEF_FUNC_LOCAL timezone_getinitargs, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    mov edi, 1
    cmp qword [rbx + PyTimeZone.name], 1
    sbb edi, -1                 ; two with a name, one without
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbx + PyTimeZone.offset]
    INCREF_OBJ rdx, rsi
    mov [rcx], rdx
    mov rdx, [rbx + PyTimeZone.name]
    test rdx, rdx
    jz .out
    INCREF_OBJ rdx, rsi
    mov [rcx + 8], rdx
.out:
    pop rbx
    leave
    ret
END_FUNC timezone_getinitargs

;; timezone_of_seconds(rdi = an offset in seconds) -> rax = a timezone
DEF_FUNC_LOCAL timezone_of_seconds
    push rbx
    push r12
    mov rdx, rdi
    lea rdi, [rel timedelta_type]
    xor esi, esi
    xor ecx, ecx
    call delta_make             ; err: less than a day
    mov rbx, rax
    mov rdi, rax
    xor esi, esi
    call timezone_new_checked   ; err: less than a day
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC timezone_of_seconds

;; timezone_init_type() -> nothing; fills in the type's dict
DEF_FUNC timezone_init_type, 8          ; + 1 push = 16, 16-aligned
    push rbx
    call dict_new
    mov rbx, rax
    mov rdi, rax
    lea rsi, [rel timezone_new]
    call add_new_staticmethod
    ADD_FN_N tz_n_tzname, timezone_tzname, 2, 2
    ADD_FN_N tz_n_utcoffset, timezone_utcoffset, 2, 2
    ADD_FN_N tz_n_dst, timezone_dst, 2, 2
    ADD_FN_N tz_n_fromutc, timezone_fromutc, 2, 2
    ADD_FN_N tz_n_getinitargs, timezone_getinitargs, 1, 1
    DT_COMMON_DUNDERS timezone
    CSTRING rdi, "__doc__"
    CSTRING rsi, "Fixed offset from UTC implementation of tzinfo."
    mov rdx, rbx
    call core_publish_str
    lea rdi, [rel timezone_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
    xor edi, edi
    call timezone_of_seconds
    mov [rel timezone_utc], rax
    INCREF_OBJ rax, rcx
    DT_CONST "utc"
    mov rdi, -(24*60 - 1)*60
    call timezone_of_seconds
    DT_CONST "min"
    mov edi, (24*60 - 1)*60
    call timezone_of_seconds
    DT_CONST "max"
    pop rbx
    leave
    ret
END_FUNC timezone_init_type

section .rodata
CLINIC_SPEC timezone_spec, "timezone", 0, 1, 2, 2, "offset", "name"
tz_tp_tzinfo:     db "datetime.tzinfo", 0
tz_tp_timezone:   db "datetime.timezone", 0
tz_n_tzname:      db "tzname", 0
tz_n_utcoffset:   db "utcoffset", 0
tz_n_dst:         db "dst", 0
tz_n_fromutc:     db "fromutc", 0
tz_n_getinitargs: db "__getinitargs__", 0

section .data
DT_TYPE tzinfo_type, tz_tp_tzinfo, PyObject_size, gc_dealloc, 0, 0, 0, 0, tzinfo_construct, 0, 0, TYPE_FLAG_BASETYPE, tzinfo_traverse, tzinfo_clear
DT_TYPE timezone_type, tz_tp_timezone, PyTimeZone_size, timezone_dealloc, timezone_repr, timezone_str, timezone_hash, timezone_richcompare, timezone_construct, 0, tzinfo_type, TYPE_FLAG_FINAL, 0, 0

section .bss
alignb 8
global timezone_utc
timezone_utc: resq 1            ; datetime.timezone.utc
