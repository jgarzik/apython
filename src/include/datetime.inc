; datetime.inc - what the parts of _datetime share.
%ifndef DATETIME_INC
%define DATETIME_INC

struc PyDelta
    OB_HEAD
    .hash:         resq 1       ; 0 = not computed
    .days:         resq 1
    .seconds:      resq 1       ; in [0, 86400)
    .microseconds: resq 1       ; in [0, 1000000)
endstruc

;; A date, a time and a datetime are one object, and the half one of them has
;; no use for stays zero.  The ten bytes are what pickles hold and what two
;; values are compared and hashed by, so numbers in them are big-endian.
struc PyDt
    OB_HEAD
    .hash:         resq 1       ; 0 = not computed
    .tzinfo:       resq 1       ; owned, or 0 for a naive one
    .year:         resb 2
    .month:        resb 1
    .day:          resb 1
    .hour:         resb 1
    .minute:       resb 1
    .second:       resb 1
    .microsecond:  resb 3
    .fold:         resb 1
    .pad:          resb 5
endstruc
DT_DATE_BYTES equ 4             ; from .year
DT_TIME_BYTES equ 6             ; from .hour
DT_BOTH_BYTES equ 10            ; from .year

struc PyTimeZone
    OB_HEAD
    .offset:       resq 1       ; a timedelta, owned
    .name:         resq 1       ; a str, owned, or 0
endstruc

;; The same taken apart, in a frame.
struc DtF
    .year:         resq 1
    .month:        resq 1
    .day:          resq 1
    .hour:         resq 1
    .minute:       resq 1
    .second:       resq 1
    .us:           resq 1
    .tz:           resq 1       ; borrowed; 0 or None for a naive one
    .fold:         resq 1
endstruc

DT_DATE equ 1                   ; which half of a DtF a call is about
DT_TIME equ 2
DT_BOTH equ 3

DT_MAXORDINAL   equ 3652059
DT_EPOCH        equ 719163      ; date(1970, 1, 1).toordinal()
DT_DAY_SECONDS  equ 86400
DT_MAX_DELTA    equ 999999999

;; Names looked up on other people's objects, interned when the module is made.
%macro DT_NAMES 1-*
    %assign %%i 0
    %rep %0
        DTN_%1 equ %%i
        %assign %%i %%i + 1
        %rotate 1
    %endrep
    DTN_COUNT equ %%i
%endmacro
%define DT_NAME_LIST utcoffset, dst, tzname, fromutc, isoformat, strftime, \
    timetuple, fromtimestamp, replace, tzinfo, time, struct_time, \
    __getinitargs__, __getstate__, _strptime, _strptime_datetime, fold, \
    as_integer_ratio
DT_NAMES DT_NAME_LIST

%macro DT_INT 2                 ; %1 = the Value, %2 = a small integer
    mov %1, V_INT(0)
    add %1, %2
%endmacro

%macro DT_GETSET 2              ; %1 = name, %2 = getter; the dict is in rbx
    mov rdi, rbx
    lea rsi, [rel %1]
    lea rdx, [rel %2]
    xor ecx, ecx
    call dict_add_getset
%endmacro

;; DT_GETTER name, field -- name(rdi = a date, time or datetime) -> rax = int
%macro DT_GETTER 2
DEF_FUNC_BARE %1
    movzx eax, byte [rdi + PyDt.%2]
    mov rcx, V_INT(0)
    add rax, rcx
    ret
END_FUNC %1
%endmacro

;; DT_CONST "name", its value in rax, owned; the dict is in rbx
%macro DT_CONST 1
    push rax
    push rax
    CSTRING rdi, %1
    mov rsi, rax
    mov rdx, rbx
    call core_publish
    pop rdi
    pop rdi
    call obj_decref
%endmacro

;; The comparisons, hash, repr and str a type's dict holds by name.
%macro DT_COMMON_DUNDERS 1      ; %1 = the prefix methods/object.asm uses
    ADD_DUNDER mn___repr__, %1_method_repr, 1
    ADD_DUNDER mn___str__, %1_method_str, 1
    ADD_DUNDER mn___hash__, %1_method_hash, 1
    ADD_DUNDER mn___lt__, %1_method_lt, 2
    ADD_DUNDER mn___le__, %1_method_le, 2
    ADD_DUNDER mn___eq__, %1_method_eq, 2
    ADD_DUNDER mn___ne__, %1_method_ne, 2
    ADD_DUNDER mn___gt__, %1_method_gt, 2
    ADD_DUNDER mn___ge__, %1_method_ge, 2
%endmacro
extern mn___getattribute__
extern object_method_getattribute
extern mn___repr__
extern mn___str__
extern mn___hash__
extern mn___lt__
extern mn___le__
extern mn___eq__
extern mn___ne__
extern mn___gt__
extern mn___ge__

;; The ob_type of a static type of this module, all 33 words.
;; %1 label, %2 name, %3 size, %4 dealloc, %5 repr, %6 str, %7 hash,
;; %8 richcompare, %9 new, %10 numbers, %11 base, %12 flags, %13 traverse,
;; %14 clear
%macro DT_TYPE 14
align 8
global %1
%1:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq %2                       ; tp_name
    dq %3                       ; tp_basicsize
    dq %4                       ; tp_dealloc
    dq %5                       ; tp_repr
    dq %6                       ; tp_str
    dq %7                       ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq instance_setattr         ; tp_setattr
    dq %8                       ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq %9                       ; tp_new
    dq %10                      ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq %11                      ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq %12 | TYPE_FLAG_MRO_HAS_DATA_DESCR ; tp_flags
    dq 0                        ; tp_bases
    dq %13                      ; tp_traverse
    dq %14                      ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
%endmacro

%endif ; DATETIME_INC
