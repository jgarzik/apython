; zoneinfo.asm - _zoneinfo: ZoneInfo, a time zone read from a TZif file.
;
; zoneinfo._common.load_data() takes the file apart; this keeps what it found
; as plain numbers, and answers utcoffset(), dst(), tzname() and fromutc()
; from them.  A zone does not change once it is built, so reading one takes
; no lock.

%include "macros.inc"
%include "object.inc"
%include "methodinit.inc"
%include "clinic.inc"
%include "datetime.inc"

extern add_new_staticmethod
extern ap_free
extern ap_malloc
extern async_import
extern async_import_attr
extern builtin_func_new_checked
extern builtin_setattr
extern builtin_sub_alloc
extern clinic_bind
extern core_publish
extern core_publish_str
extern datetime_shift
extern datetime_type
extern delta_make
extern dict_add_member
extern dict_get
extern dict_new
extern dict_set
extern dict_set_str
extern dt_days_in_month
extern dt_type_is
extern dt_ymd_to_ord
extern exc_IndexError_type
extern exc_SystemError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_format
extern exc_set_context
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_visit_subclass
extern instance_setattr
extern mn___reduce__
extern mn___repr__
extern mn___str__
extern module_new
extern new_check_class
extern none_singleton
extern obj_as_c_long
extern obj_call_n
extern obj_decref
extern obj_is_true
extern obj_richcompare_bool
extern pk_getattr
extern str_from_cstr_heap
extern str_intern_cstr
extern str_new
extern str_vformat
extern timedelta_type
extern tuple_from_iterable
extern tuple_new
extern type_stamp_methods
extern tuple_type
extern type_type
extern tzinfo_type

;; What applies between two transitions.
struc TtInfo
    .utcoff:    resq 1          ; a timedelta, owned
    .dstoff:    resq 1          ; a timedelta, owned
    .tzname:    resq 1          ; a str, owned
    .secs:      resq 1          ; .utcoff in seconds
endstruc
TTINFO_SHIFT equ 5

;; When, in any year, a rule such as "M3.2.0/2" or "J60" has the clocks change.
struc TzRule
    .by_month:  resq 1          ; 1 for the first form
    .month:     resq 1
    .week:      resq 1          ; 1 to 5, the last being "the last"
    .day:       resq 1          ; from Sunday = 0; or the day of the year
    .julian:    resq 1          ; 1: a leap day is not counted
    .secs:      resq 1          ; into that day, and it may be outside it
endstruc

struc PyZone
    OB_HEAD
    .key:       resq 1          ; owned; None for one read from a nameless file
    .file_repr: resq 1          ; owned, or 0 if it was found by key
    .ntrans:    resq 1
    .ntt:       resq 1
    .utc:       resq 1          ; the transitions, ascending: ap_malloc'd
    .wall:      resq 2          ; the same in local time, for either fold; both
                                ; are in the block of .utc
    .ttx:       resq 1          ; the TtInfo * after each one
    .tt:        resq 1          ; every TtInfo: ap_malloc'd
    .before:    resq 1          ; the TtInfo * ahead of the first transition
    .std:       resb TtInfo_size ; after the last one, as the TZ string has it
    .dst:       resb TtInfo_size
    .has_dst:   resq 1
    .diff:      resq 1          ; .dst's offset less .std's
    .start:     resb TzRule_size
    .stop:      resb TzRule_size
    .fixed:     resq 1          ; 1 if no datetime is needed to answer
    .source:    resq 1          ; ZS_*
endstruc
ZS_NOCACHE equ 0
ZS_CACHE   equ 1
ZS_FILE    equ 2

;; A datetime as zi_local_ts reads it.
struc LocalTs
    .ts:        resq 1          ; seconds from 1970 on its own clock
    .year:      resq 1
    .fold:      resq 1
endstruc

ZONE_RECENT equ 8               ; how many zones are kept alive for their key

;; The names looked up on other objects, interned when the module is made.
%macro ZI_NAMES 1-*
    %assign %%i 0
    %rep %0
        ZIN_%1 equ %%i
        %assign %%i %%i + 1
        %rotate 1
    %endrep
    ZIN_COUNT equ %%i
%endmacro
%define ZI_NAME_LIST load_tzdata, load_data, close, get, setdefault, clear, pop, \
    _weak_cache, _unpickle, toordinal, hour, minute, second, year, fold, replace
ZI_NAMES ZI_NAME_LIST

section .text

;; ############################################################################
;;                       OTHER PEOPLE'S OBJECTS
;; ############################################################################

;; zi_call(rdi = Value, esi = ZIN_*, rdx = arguments, rcx = how many) -> rax =
;;   what the method gives, owned
;; Fails: 0
ZCA_ARGS  equ 8
ZCA_N     equ 16
ZCA_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL zi_call, ZCA_FRAME
    push rbx
    mov [rbp - ZCA_ARGS], rdx
    mov [rbp - ZCA_N], rcx
    lea rax, [rel zi_names]
    mov esi, esi
    mov rsi, [rax + rsi*8]
    call pk_getattr
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    mov rsi, [rbp - ZCA_ARGS]
    mov rdx, [rbp - ZCA_N]
    call obj_call_n             ; err: 0 is the answer then
    mov rdi, rbx
    mov rbx, rax
    DECREF_V rdi, rcx
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
END_FUNC zi_call

;; zi_long_of(rdi = a Value, owned, or 0 if getting it failed) -> rax = it as
;;   an int64, rdx = 0; the Value is released
;; Fails: rdx = -1
ZLO_RDX   equ 8
ZLO_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL zi_long_of, ZLO_FRAME
    push rbx
    test rdi, rdi
    jz .failed
    mov rbx, rdi
    call obj_as_c_long          ; err: told by rdx
    mov [rbp - ZLO_RDX], rdx
    mov rdi, rbx
    mov rbx, rax
    DECREF_V rdi, rcx
    mov rax, rbx
    mov rdx, [rbp - ZLO_RDX]
.out:
    pop rbx
    leave
    ret
.failed:
    mov rdx, -1
    jmp .out
END_FUNC zi_long_of

;; zi_local_ts(rdi = a datetime, or what looks like one, rsi = a LocalTs)
;;   -> eax = 0; fills it in
;; Fails: -1
DEF_FUNC_LOCAL zi_local_ts
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    V_TEST_PTR rdi, rax
    ja .ask
    IS_OBJ_TYPE rdi, datetime_type
    jne .ask
    movzx edi, word [rbx + PyDt.year]
    rol di, 8
    mov [r12 + LocalTs.year], rdi
    movzx esi, byte [rbx + PyDt.month]
    movzx edx, byte [rbx + PyDt.day]
    call dt_ymd_to_ord
    sub eax, DT_EPOCH
    cdqe
    imul rax, rax, DT_DAY_SECONDS
    movzx ecx, byte [rbx + PyDt.hour]
    imul ecx, ecx, 3600
    add rax, rcx
    movzx ecx, byte [rbx + PyDt.minute]
    imul ecx, ecx, 60
    add rax, rcx
    movzx ecx, byte [rbx + PyDt.second]
    add rax, rcx
    mov [r12 + LocalTs.ts], rax
    movzx ecx, byte [rbx + PyDt.fold]
    mov [r12 + LocalTs.fold], rcx
.ok:
    xor eax, eax
.out:
    pop r12
    pop rbx
    leave
    ret

.ask:
    ; A subclass may have its own idea of any of these.
    mov rdi, rbx
    mov esi, ZIN_toordinal
    xor edx, edx
    xor ecx, ecx
    call zi_call                ; err: zi_long_of passes it on
    mov rdi, rax
    call zi_long_of             ; err: told by rdx
    test rdx, rdx
    jnz .fail
    sub rax, DT_EPOCH
    imul rax, rax, DT_DAY_SECONDS
    mov [r12 + LocalTs.ts], rax
%macro ZI_ASK 2                 ; %1 = the attribute, %2 = its seconds
    mov rdi, rbx
    mov rsi, [rel zi_names + ZIN_%1*8]
    call pk_getattr             ; err: zi_long_of passes it on
    mov rdi, rax
    call zi_long_of             ; err: told by rdx
    test rdx, rdx
    jnz .fail
    imul rax, rax, %2
    add [r12 + LocalTs.ts], rax
%endmacro
    ZI_ASK hour, 3600
    ZI_ASK minute, 60
    ZI_ASK second, 1
%unmacro ZI_ASK 2
    mov rdi, rbx
    lea rsi, [rel datetime_type]
    call dt_type_is
    test eax, eax
    jz .foreign
    movzx eax, word [rbx + PyDt.year]
    rol ax, 8
    mov [r12 + LocalTs.year], rax
    movzx ecx, byte [rbx + PyDt.fold]
    mov [r12 + LocalTs.fold], rcx
    jmp .ok
.foreign:
    mov rdi, rbx
    mov rsi, [rel zi_names + ZIN_year*8]
    call pk_getattr             ; err: zi_long_of passes it on
    mov rdi, rax
    call zi_long_of             ; err: told by rdx
    test rdx, rdx
    jnz .fail
    dec rax
    cmp rax, 9999
    jae .bad_year
    inc rax
    mov [r12 + LocalTs.year], rax
    mov rdi, rbx
    mov rsi, [rel zi_names + ZIN_fold*8]
    call pk_getattr             ; err: zi_long_of passes it on
    mov rdi, rax
    call zi_long_of             ; err: told by rdx
    test rdx, rdx
    jnz .fail
    test rax, rax
    setnz al
    movzx eax, al
    mov [r12 + LocalTs.fold], rax
    jmp .ok
.bad_year:
    SET_EXC exc_ValueError_type, "year is out of range"
.fail:
    mov rax, -1
    jmp .out
END_FUNC zi_local_ts

;; ############################################################################
;;                       FINDING WHAT APPLIES
;; ############################################################################

;; zi_bisect(rdi = int64s, ascending, rsi = how many, rdx = a number)
;;   -> rax = how many of them are not above it
;; ABI: leaf
DEF_FUNC_BARE_LOCAL zi_bisect
    xor eax, eax
.next:
    cmp rax, rsi
    jae .done
    lea rcx, [rax + rsi]
    shr rcx, 1
    cmp [rdi + rcx*8], rdx
    jle .after
    mov rsi, rcx
    jmp .next
.after:
    lea rax, [rcx + 1]
    jmp .next
.done:
    ret
END_FUNC zi_bisect

;; zi_rule_at(rdi = a TzRule, esi = a year) -> rax = when it falls that year,
;;   in seconds from 1970 on the clock that is about to change
DEF_FUNC_LOCAL zi_rule_at
    push rbx
    push r12
    mov rbx, rdi
    mov r12d, esi
    mov edi, esi
    mov esi, 1
    mov edx, 1
    cmp qword [rbx + TzRule.by_month], 0
    je .by_day
    mov esi, [rbx + TzRule.month]
    call dt_ymd_to_ord
    push rax
    push rax
    ; Ordinal 1 was a Monday, so this counts from Sunday = 0, as .day does.
    xor edx, edx
    mov ecx, 7
    div ecx
    mov eax, [rbx + TzRule.day]
    sub eax, edx                ; days on to the first such day
    jns .first
    add eax, 7
.first:
    mov ecx, [rbx + TzRule.week]
    dec ecx
    imul ecx, ecx, 7
    add eax, ecx
    push rax
    push rax
    mov edi, r12d
    mov esi, [rbx + TzRule.month]
    call dt_days_in_month
    pop rcx
    pop rcx
    cmp ecx, eax
    jb .in_month
    sub ecx, 7                  ; there is no fifth: the last one, then
.in_month:
    pop rax
    pop rax
    add eax, ecx
    jmp .ordinal
.by_day:
    call dt_ymd_to_ord
    dec eax
    add eax, [rbx + TzRule.day]
    cmp qword [rbx + TzRule.julian], 0
    je .ordinal
    cmp dword [rbx + TzRule.day], 59
    jb .ordinal
    push rax
    push rax
    mov edi, r12d
    mov esi, 2
    call dt_days_in_month
    sub eax, 28                 ; 1 in a leap year
    pop rcx
    pop rcx
    add eax, ecx
.ordinal:
    sub eax, DT_EPOCH
    cdqe
    imul rax, rax, DT_DAY_SECONDS
    add rax, [rbx + TzRule.secs]
    pop r12
    pop rbx
    leave
    ret
END_FUNC zi_rule_at

;; zi_after(rdi = a zone, rsi = a LocalTs) -> rax = the TtInfo * its TZ string
;;   gives for that local time
ZAF_START equ 8
ZAF_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL zi_after, ZAF_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    lea rax, [rbx + PyZone.std]
    cmp qword [rbx + PyZone.has_dst], 0
    je .out
    lea rdi, [rbx + PyZone.start]
    mov esi, [r12 + LocalTs.year]
    call zi_rule_at
    mov [rbp - ZAF_START], rax
    lea rdi, [rbx + PyZone.stop]
    mov esi, [r12 + LocalTs.year]
    call zi_rule_at
    mov rcx, [rbp - ZAF_START]
    ; What has the smaller offset lasts from the end of the gap to the end of
    ; the fold when fold is 0, and from the start of one to the start of the
    ; other when it is 1.
    mov rdx, [rbx + PyZone.diff]
    xor esi, esi
    test rdx, rdx
    setns sil
    cmp [r12 + LocalTs.fold], rsi
    jne .move_start
    sub rax, rdx
    jmp .moved
.move_start:
    add rcx, rdx
.moved:
    mov rdx, [r12 + LocalTs.ts]
    call zi_between
    lea rax, [rbx + PyZone.std]
    lea rdx, [rbx + PyZone.dst]
    test ecx, ecx
    cmovnz rax, rdx
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC zi_after

;; zi_between(rcx = the start, rax = the stop, rdx = a time) -> ecx = 1 if it
;;   is between them, round the end of the year if the start is the later
;; Keeps all but rcx, r8 and r9.
;; ABI: leaf
DEF_FUNC_BARE_LOCAL zi_between
    xor r8d, r8d
    xor r9d, r9d
    cmp rdx, rcx
    setge r8b
    cmp rdx, rax
    setl r9b
    cmp rcx, rax
    jge .wrapped
    and r8d, r9d
    mov ecx, r8d
    ret
.wrapped:
    or r8d, r9d
    mov ecx, r8d
    ret
END_FUNC zi_between

;; zi_after_utc(rdi = a zone, rsi = a LocalTs, in UTC) -> rax = the TtInfo *
;;   its TZ string gives for that time, edx = the fold it lands in
ZAU_START equ 8
ZAU_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL zi_after_utc, ZAU_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    lea rax, [rbx + PyZone.std]
    xor edx, edx
    cmp qword [rbx + PyZone.has_dst], 0
    je .out
    lea rdi, [rbx + PyZone.start]
    mov esi, [r12 + LocalTs.year]
    call zi_rule_at
    sub rax, [rbx + PyZone.std + TtInfo.secs]
    mov [rbp - ZAU_START], rax
    lea rdi, [rbx + PyZone.stop]
    mov esi, [r12 + LocalTs.year]
    call zi_rule_at
    sub rax, [rbx + PyZone.dst + TtInfo.secs]
    mov rcx, [rbp - ZAU_START]
    mov rdx, [r12 + LocalTs.ts]
    call zi_between
    ; An hour is had twice after whichever change puts the clocks back: the
    ; stop, or the start where summer time is the one behind.
    mov rsi, [rbx + PyZone.diff]
    test rsi, rsi
    jg .back
    mov rax, [rbp - ZAU_START]
    neg rsi
.back:
    sub rdx, rax                ; how long ago it was
    cmp rdx, rsi
    setb dl
    movzx edx, dl
    lea rax, [rbx + PyZone.std]
    lea rsi, [rbx + PyZone.dst]
    test ecx, ecx
    cmovnz rax, rsi
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC zi_after_utc

;; zi_find(rdi = a zone, rsi = a datetime, or None) -> rax = the TtInfo * that
;;   applies, borrowed
;; Fails: 0
ZFI_TS    equ LocalTs_size
ZFI_FRAME equ LocalTs_size      ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL zi_find, ZFI_FRAME
    push rbx
    mov rbx, rdi
    IS_NONE rsi
    je .no_datetime
    mov rdi, rsi
    lea rsi, [rbp - ZFI_TS]
    call zi_local_ts
    ERR_M1 .fail
    mov rcx, [rbp - ZFI_TS + LocalTs.fold]
    mov rdi, [rbx + PyZone.wall + rcx*8]
    mov rsi, [rbx + PyZone.ntrans]
    test rsi, rsi
    jz .after
    mov rdx, [rbp - ZFI_TS + LocalTs.ts]
    cmp rdx, [rdi]
    jl .before
    cmp rdx, [rdi + rsi*8 - 8]
    jg .after
    call zi_bisect
    mov rcx, [rbx + PyZone.ttx]
    mov rax, [rcx + rax*8 - 8]
    jmp .out
.before:
    mov rax, [rbx + PyZone.before]
    jmp .out
.after:
    mov rdi, rbx
    lea rsi, [rbp - ZFI_TS]
    call zi_after
.out:
    pop rbx
    leave
    ret
.no_datetime:
    ; What a datetime.time asks with: only a zone that never changes can say.
    lea rax, [rbx + PyZone.std]
    lea rcx, [rel zi_no_ttinfo]
    cmp qword [rbx + PyZone.fixed], 0
    cmove rax, rcx
    jmp .out
.fail:
    RET_NULL
    jmp .out
END_FUNC zi_find

;; ############################################################################
;;                       THE TZ STRING
;; ############################################################################

;; The parsers below share a cursor, r12: each is called with it on what it is
;; to read, and leaves it after that.

;; zi_digits(ecx = the fewest, edx = the most) -> rax = the number, or -1 if
;;   there are too few digits
DEF_FUNC_BARE_LOCAL zi_digits  ; lint: callee-saved
    xor eax, eax
    xor esi, esi
.next:
    cmp esi, edx
    jae .done
    movzx edi, byte [r12]
    sub edi, '0'
    cmp edi, 9
    ja .end_of_digits
    lea eax, [rax + rax*4]
    lea eax, [rdi + rax*2]
    inc r12
    inc esi
    jmp .next
.end_of_digits:
    cmp esi, ecx
    jae .done
    mov rax, -1
.done:
    ret
END_FUNC zi_digits

;; zi_clock() -> eax = 0, rdx = the seconds in "[+|-]h[hh][:mm[:ss]]", ecx =
;;   the hours; or eax = -1 if that is not what is there
DEF_FUNC_LOCAL zi_clock  ; lint: callee-saved
    push rbx
    push r13
    push r14
    push r15
    xor r13d, r13d              ; 1 for a minus
    movzx eax, byte [r12]
    cmp eax, '+'
    je .signed
    cmp eax, '-'
    jne .hours
    inc r13d
.signed:
    inc r12
.hours:
    mov ecx, 1
    mov edx, 3
    call zi_digits
    test eax, eax
    js .fail
    mov r14d, eax
    imul ebx, eax, 3600
    mov r15d, 60                ; what the next two digits count
.part:
    cmp byte [r12], ':'
    jne .done
    inc r12
    mov ecx, 2
    mov edx, 2
    call zi_digits
    test eax, eax
    js .fail
    imul eax, r15d
    add ebx, eax
    cmp r15d, 1
    je .done
    mov r15d, 1
    jmp .part
.done:
    movsxd rdx, ebx
    mov ecx, r14d
    test r13d, r13d
    jz .positive
    neg rdx
    neg ecx
.positive:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop rbx
    leave
    ret
.fail:
    mov eax, -1
    jmp .out
END_FUNC zi_clock

;; zi_offset() -> eax = 0, rdx = the UTC offset in seconds, east of Greenwich
;;   being positive, which is not how it is written; or eax = -1
DEF_FUNC_LOCAL zi_offset
    call zi_clock
    test eax, eax
    js .out
    add ecx, 24
    cmp ecx, 48
    ja .fail
    neg rdx
.out:
    leave
    ret
.fail:
    mov eax, -1
    leave
    ret
END_FUNC zi_offset

;; zi_abbr() -> rax = a zone's abbreviation, as a str; or 0 if there is none,
;;   which is not an exception
DEF_FUNC_LOCAL zi_abbr, 8  ; lint: callee-saved (+ 1 push = 16, 16-aligned)
    push rbx
    mov rbx, r12
    cmp byte [r12], '<'
    je .quoted
.letter:
    movzx eax, byte [r12]
    or eax, 0x20
    sub eax, 'a'
    cmp eax, 25
    ja .end_of_letters
    inc r12
    jmp .letter
.end_of_letters:
    mov rdi, rbx
    mov rsi, r12
    sub rsi, rbx
    jz .none
    call str_new
.out:
    pop rbx
    leave
    ret
.quoted:
    inc rbx
.in_quotes:
    inc r12
    movzx eax, byte [r12]
    cmp eax, '>'
    je .end_of_quotes
    cmp eax, '+'
    je .in_quotes
    cmp eax, '-'
    je .in_quotes
    lea ecx, [rax - '0']
    cmp ecx, 9
    jbe .in_quotes
    or eax, 0x20
    sub eax, 'a'
    cmp eax, 25
    jbe .in_quotes
.none:
    xor eax, eax
    jmp .out
.end_of_quotes:
    mov rdi, rbx
    mov rsi, r12
    sub rsi, rbx
    inc r12
    call str_new
    jmp .out
END_FUNC zi_abbr

;; zi_rule(rdi = a TzRule) -> eax = 0, and it is what was there; or eax = -1
DEF_FUNC_LOCAL zi_rule, 8  ; lint: callee-saved (+ 1 push = 16, 16-aligned)
    push rbx
    mov rbx, rdi
    mov qword [rbx + TzRule.secs], 2*3600   ; two in the morning, if it does
                                            ; not say
    movzx eax, byte [r12]
    cmp eax, 'M'
    je .by_month
    xor ecx, ecx
    cmp eax, 'J'
    jne .numbered
    inc ecx
    inc r12
.numbered:
    mov [rbx + TzRule.julian], rcx
    mov qword [rbx + TzRule.by_month], 0
    mov ecx, 1
    mov edx, 3
    call zi_digits
    cmp rax, [rbx + TzRule.julian]  ; those count from 1
    jl .fail
    cmp rax, 365
    jg .fail
    mov [rbx + TzRule.day], rax
    jmp .time
.by_month:
    mov qword [rbx + TzRule.by_month], 1
    inc r12
    mov ecx, 1
    mov edx, 2
    call zi_digits
    mov [rbx + TzRule.month], rax
    dec rax
    cmp rax, 11
    ja .fail
    cmp byte [r12], '.'
    jne .fail
    inc r12
    mov ecx, 1
    mov edx, 1
    call zi_digits
    mov [rbx + TzRule.week], rax
    dec rax
    cmp rax, 4
    ja .fail
    cmp byte [r12], '.'
    jne .fail
    inc r12
    mov ecx, 1
    mov edx, 1
    call zi_digits
    mov [rbx + TzRule.day], rax
    cmp rax, 6
    ja .fail
.time:
    cmp byte [r12], '/'
    jne .ok
    inc r12
    call zi_clock
    test eax, eax
    js .fail
    add ecx, 167                ; RFC 8536 lets it be days away
    cmp ecx, 2*167
    ja .fail
    mov [rbx + TzRule.secs], rdx
.ok:
    xor eax, eax
.out:
    pop rbx
    leave
    ret
.fail:
    mov eax, -1
    jmp .out
END_FUNC zi_rule

;; zi_parse(rdi = a zone being built, rsi = a TZ string, as bytes) -> eax = 0;
;;   its .std, .dst and rules are what that says
;; Fails: -1
ZPA_STD   equ 8                 ; the abbreviations, owned
ZPA_DST   equ 16
ZPA_OFF   equ 24                ; the standard offset
ZPA_FRAME equ 24                ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL zi_parse, ZPA_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r13, rsi
    xor eax, eax
    mov [rbp - ZPA_STD], rax
    mov [rbp - ZPA_DST], rax
    V_TEST_PTR rsi, rax
    ja .not_bytes
    mov rax, [rsi + PyObject.ob_type]
    extern bytes_type
    IS_TYPE rax, bytes_type
    je .is_bytes
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jz .not_bytes
.is_bytes:
    lea r12, [rsi + PyBytesObject.data]     ; a NUL follows it, and ends it
    call zi_abbr
    mov [rbp - ZPA_STD], rax
    CSTRING rsi, "Invalid STD format in %R"
    test rax, rax
    jz .refuse
    call zi_offset
    mov [rbp - ZPA_OFF], rdx
    CSTRING rsi, "Invalid STD offset in %R"
    test eax, eax
    js .refuse
    lea rdi, [rbx + PyZone.std]
    mov rsi, rdx
    xor edx, edx
    mov rcx, [rbp - ZPA_STD]
    call zi_ttinfo
    ERR_M1 .fail
    cmp byte [r12], 0
    je .ok                      ; no summer time

    call zi_abbr
    mov [rbp - ZPA_DST], rax
    CSTRING rsi, "Invalid DST format in %R"
    test rax, rax
    jz .refuse
    mov rdx, [rbp - ZPA_OFF]
    add rdx, 3600
    cmp byte [r12], ','
    je .have_offset
    call zi_offset
    CSTRING rsi, "Invalid DST offset in %R"
    test eax, eax
    js .refuse
.have_offset:
    lea rdi, [rbx + PyZone.dst]
    mov rsi, rdx
    sub rdx, [rbp - ZPA_OFF]
    mov [rbx + PyZone.diff], rdx
    mov rcx, [rbp - ZPA_DST]
    call zi_ttinfo
    ERR_M1 .fail
    mov qword [rbx + PyZone.has_dst], 1

    CSTRING rsi, "Missing transition rules in TZ string: %R"
    cmp byte [r12], ','
    jne .refuse
    inc r12
    lea rdi, [rbx + PyZone.start]
    call zi_rule
    CSTRING rsi, "Malformed transition rule in TZ string: %R"
    test eax, eax
    js .refuse
    CSTRING rsi, "Missing transition rules in TZ string: %R"
    cmp byte [r12], ','
    jne .refuse
    inc r12
    lea rdi, [rbx + PyZone.stop]
    call zi_rule
    CSTRING rsi, "Malformed transition rule in TZ string: %R"
    test eax, eax
    js .refuse
    CSTRING rsi, "Extraneous characters at end of TZ string: %R"
    cmp byte [r12], 0
    jne .refuse
.ok:
    xor ebx, ebx
.out:
    mov rdi, [rbp - ZPA_STD]
    call obj_decref
    mov rdi, [rbp - ZPA_DST]
    call obj_decref
    mov rax, rbx
    pop r13
    pop r12
    pop rbx
    leave
    ret
.not_bytes:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "expected bytes, %T found"
    jmp .format
.refuse:
    lea rdi, [rel exc_ValueError_type]
.format:
    mov rdx, r13
    call exc_format
.fail:
    mov rbx, -1
    jmp .out
END_FUNC zi_parse

;; ############################################################################
;;                       BUILDING A ZONE
;; ############################################################################

;; zi_zeroed(rdi = a count of qwords) -> rax = a zeroed block of them
DEF_FUNC_LOCAL zi_zeroed, 8     ; + 1 push = 16, 16-aligned
    push rbx
    lea rbx, [rdi + 1]
    lea rdi, [rbx*8]
    call ap_malloc
    mov rdi, rax
    mov rdx, rax
    mov rcx, rbx
    xor eax, eax
    rep stosq
    mov rax, rdx
    pop rbx
    leave
    ret
END_FUNC zi_zeroed

;; zi_delta(rdi = seconds) -> rax = a timedelta of them, the same one each time
;; Fails: 0
ZDE_SECS  equ 8
ZDE_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL zi_delta, ZDE_FRAME
    push rbx
    mov [rbp - ZDE_SECS], rdi
    movsxd rax, edi
    cmp rax, rdi
    jne .make                   ; no file has one of those
    mov rsi, V_INT(0)
    add rsi, rdi
    mov rdi, [rel zi_deltas]
    call dict_get               ; err: an int always hashes
    test rax, rax
    jnz .out
.make:
    lea rdi, [rel timedelta_type]
    xor esi, esi
    mov rdx, [rbp - ZDE_SECS]
    xor ecx, ecx
    call delta_make
    ERR_NULL .out
    mov rbx, rax
    mov rcx, [rbp - ZDE_SECS]
    movsxd rdx, ecx
    cmp rdx, rcx
    jne .out
    mov rdi, [rel zi_deltas]
    mov rsi, V_INT(0)
    add rsi, [rbp - ZDE_SECS]
    mov rdx, rax
    call dict_set               ; err: an int always hashes
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
END_FUNC zi_delta

;; zi_ttinfo(rdi = a zeroed TtInfo, rsi = the UTC offset, rdx = the summer
;;   time in it, both in seconds, rcx = the name) -> eax = 0; fills it in
;; Fails: -1
ZTT_DST   equ 8
ZTT_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL zi_ttinfo, ZTT_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - ZTT_DST], rdx
    mov r12, rcx
    mov [rbx + TtInfo.secs], rsi
    mov rdi, rsi
    call zi_delta
    ERR_NULL .fail
    mov [rbx + TtInfo.utcoff], rax
    mov rdi, [rbp - ZTT_DST]
    call zi_delta
    ERR_NULL .fail
    mov [rbx + TtInfo.dstoff], rax
    mov rax, r12
    INCREF_V rax, rcx
    mov [rbx + TtInfo.tzname], rax
    xor eax, eax
.out:
    pop r12
    pop rbx
    leave
    ret
.fail:
    mov rax, -1
    jmp .out
END_FUNC zi_ttinfo

;; zi_drop_ttinfo(rdi = a TtInfo) -> nothing; releases what it holds
DEF_FUNC_LOCAL zi_drop_ttinfo, 8        ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + TtInfo.utcoff]
    call obj_decref
    mov rdi, [rbx + TtInfo.dstoff]
    call obj_decref
    mov rdi, [rbx + TtInfo.tzname]
    XDECREF_V rdi, rax
    pop rbx
    leave
    ret
END_FUNC zi_drop_ttinfo

;; zi_len(rdi = a Value) -> rax = its length, if it is a tuple
;; Fails: -1
DEF_FUNC_LOCAL zi_len
    V_TEST_PTR rdi, rax
    ja .fail
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, tuple_type
    je .ok
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_TUPLE_SUBCLASS
    jz .fail
.ok:
    mov rax, [rdi + PyTupleObject.ob_size]
    leave
    ret
.fail:
    SET_EXC exc_SystemError_type, "bad argument to internal function"
    mov rax, -1
    leave
    ret
END_FUNC zi_len

;; zi_item(rdi = a Value, rsi = an index) -> rax = that item, borrowed, if it
;;   is a tuple and has one
;; Fails: 0
ZIT_INDEX equ 8
ZIT_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL zi_item, ZIT_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - ZIT_INDEX], rsi
    call zi_len
    ERR_M1 .fail
    mov rsi, [rbp - ZIT_INDEX]
    cmp rsi, rax
    jae .short
    mov rax, [rbx + PyTupleObject.ob_item]
    mov rax, [rax + rsi*8]
.out:
    pop rbx
    leave
    ret
.short:
    SET_EXC exc_IndexError_type, "tuple index out of range"
.fail:
    RET_NULL
    jmp .out
END_FUNC zi_item

;; zi_item_long(rdi = a tuple, rsi = an index) -> rax = that item as an int64,
;;   rdx = 0
;; Fails: rdx = -1
DEF_FUNC_LOCAL zi_item_long
    call zi_item
    ERR_NULL .fail
    mov rdi, rax
    call obj_as_c_long          ; err: told by rdx
    leave
    ret
.fail:
    mov rdx, -1
    leave
    ret
END_FUNC zi_item_long

;; zi_load(rdi = a new zone, rsi = a binary file) -> eax = 0; the zone is what
;;   the file says.  What a failure leaves in it zi_dealloc releases.
;; Fails: -1
ZLD_PARTS equ 48                ; what load_data() gave, borrowed from it:
ZLD_IDX   equ 48                ;   the ttinfo each transition leads to
ZLD_UTC   equ 40                ;   when each is
ZLD_OFF   equ 32                ;   the ttinfos' offsets,
ZLD_ISDST equ 24                ;   whether they are summer time,
ZLD_ABBR  equ 16                ;   and their names
ZLD_TZ    equ 8                 ;   the TZ string, or None
ZLD_DATA  equ 56                ; what load_data() gave, owned
ZLD_FILE  equ 64
ZLD_TMP   equ 72                ; a block: r12, r13, r14 and ZLD_OFFS are in it
ZLD_OFFS  equ 80                ; the offsets, as numbers
ZLD_FRAME equ 88                ; + 5 pushes = 128, 16-aligned
DEF_FUNC_LOCAL zi_load, ZLD_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov [rbp - ZLD_FILE], rsi
    xor eax, eax
    mov [rbp - ZLD_DATA], rax
    mov [rbp - ZLD_TMP], rax
    mov rdi, [rel zi_common]
    mov esi, ZIN_load_data
    lea rdx, [rbp - ZLD_FILE]
    mov ecx, 1
    call zi_call
    ERR_NULL .fail
    mov [rbp - ZLD_DATA], rax
    V_TEST_PTR rax, rcx
    ja .not_tuple
    IS_OBJ_TYPE rax, tuple_type
    jne .not_tuple
    xor r15d, r15d
.part:
    mov rdi, [rbp - ZLD_DATA]
    mov rsi, r15
    call zi_item
    ERR_NULL .fail
    mov [rbp - ZLD_PARTS + r15*8], rax
    inc r15d
    cmp r15d, 6
    jb .part

    mov rdi, [rbp - ZLD_UTC]
    call zi_len
    ERR_M1 .fail
    mov [rbx + PyZone.ntrans], rax
    mov r12, rax
    mov rdi, [rbp - ZLD_OFF]
    call zi_len
    ERR_M1 .fail
    mov r13, rax
    lea rdi, [r12 + r12*2]
    call zi_zeroed
    mov [rbx + PyZone.utc], rax
    lea rax, [rax + r12*8]
    mov [rbx + PyZone.wall], rax
    lea rax, [rax + r12*8]
    mov [rbx + PyZone.wall + 8], rax
    mov rdi, r12
    call zi_zeroed
    mov [rbx + PyZone.ttx], rax
    lea rdi, [r13*(TtInfo_size / 8)]
    call zi_zeroed
    mov [rbx + PyZone.tt], rax
    mov [rbx + PyZone.ntt], r13
    lea rdi, [r13 + r13*2]
    add rdi, r12
    call zi_zeroed
    mov [rbp - ZLD_TMP], rax
    lea rcx, [rax + r12*8]
    mov r12, rax                ; the ttinfo each transition leads to
    mov [rbp - ZLD_OFFS], rcx
    lea rcx, [rcx + r13*8]
    lea r14, [rcx + r13*8]      ; whether each ttinfo is summer time
    mov r13, rcx                ; and by how much it is

    xor r15d, r15d
.transition:
    cmp r15, [rbx + PyZone.ntrans]
    jae .transitions_read
    mov rdi, [rbp - ZLD_UTC]
    mov rsi, r15
    call zi_item_long           ; err: told by rdx
    test rdx, rdx
    jnz .fail
    mov rcx, [rbx + PyZone.utc]
    mov [rcx + r15*8], rax
    mov rdi, [rbp - ZLD_IDX]
    mov rsi, r15
    call zi_item_long           ; err: told by rdx
    test rdx, rdx
    jnz .fail
    mov [r12 + r15*8], rax
    cmp rax, [rbx + PyZone.ntt]
    jae .bad_index
    shl rax, TTINFO_SHIFT
    add rax, [rbx + PyZone.tt]
    mov rcx, [rbx + PyZone.ttx]
    mov [rcx + r15*8], rax
    inc r15
    jmp .transition
.transitions_read:

    xor r15d, r15d
.offset:
    cmp r15, [rbx + PyZone.ntt]
    jae .offsets_read
    mov rdi, [rbp - ZLD_OFF]
    mov rsi, r15
    call zi_item_long           ; err: told by rdx
    test rdx, rdx
    jnz .fail
    mov rcx, [rbp - ZLD_OFFS]
    mov [rcx + r15*8], rax
    mov rdi, [rbp - ZLD_ISDST]
    mov rsi, r15
    call zi_item
    ERR_NULL .fail
    mov rdi, rax
    call obj_is_true
    ERR_M1 .fail
    movzx eax, al
    mov [r14 + r15*8], rax
    inc r15
    jmp .offset
.offsets_read:

    mov rdi, rbx
    mov rsi, [rbp - ZLD_OFFS]
    call zi_summer_times
    mov rdi, rbx
    mov rsi, [rbp - ZLD_OFFS]
    call zi_wall_times

    xor r15d, r15d
.ttinfo:
    cmp r15, [rbx + PyZone.ntt]
    jae .ttinfos_made
    mov rdi, [rbp - ZLD_ABBR]
    mov rsi, r15
    call zi_item
    ERR_NULL .fail
    mov rcx, rax
    mov rdi, r15
    shl rdi, TTINFO_SHIFT
    add rdi, [rbx + PyZone.tt]
    cmp qword [rbx + PyZone.before], 0
    jne .not_before
    cmp qword [r14 + r15*8], 0
    jne .not_before
    mov [rbx + PyZone.before], rdi  ; the first that is not summer time
.not_before:
    mov rsi, [rbp - ZLD_OFFS]
    mov rsi, [rsi + r15*8]
    mov rdx, [r13 + r15*8]
    call zi_ttinfo
    ERR_M1 .fail
    inc r15
    jmp .ttinfo
.ttinfos_made:
    test r15, r15
    jz .have_before
    cmp qword [rbx + PyZone.before], 0
    jne .have_before
    mov rax, [rbx + PyZone.tt]
    mov [rbx + PyZone.before], rax
.have_before:

    mov rdi, [rbp - ZLD_TZ]
    IS_NONE rdi
    je .no_string
    call obj_is_true
    ERR_M1 .fail
    test eax, eax
    jz .no_string
    mov rdi, rbx
    mov rsi, [rbp - ZLD_TZ]
    call zi_parse
    ERR_M1 .fail
    jmp .string_read
.no_string:
    ; Whatever the last transition led to stays
    cmp qword [rbx + PyZone.ntt], 0
    je .no_information
    mov rax, [rbx + PyZone.ntt]
    dec rax
    shl rax, TTINFO_SHIFT
    add rax, [rbx + PyZone.tt]
    mov rcx, [rbx + PyZone.ntrans]
    test rcx, rcx
    jz .last
    mov rax, [rbx + PyZone.ttx]
    mov rax, [rax + rcx*8 - 8]
.last:
    mov rcx, [rax + TtInfo.utcoff]
    INCREF_OBJ rcx, rdx
    mov [rbx + PyZone.std + TtInfo.utcoff], rcx
    mov rcx, [rax + TtInfo.dstoff]
    INCREF_OBJ rcx, rdx
    mov [rbx + PyZone.std + TtInfo.dstoff], rcx
    mov rcx, [rax + TtInfo.tzname]
    INCREF_V rcx, rdx
    mov [rbx + PyZone.std + TtInfo.tzname], rcx
    mov rcx, [rax + TtInfo.secs]
    mov [rbx + PyZone.std + TtInfo.secs], rcx
.string_read:

    ; A time without a date can only be told its offset if there is the one.
    cmp qword [rbx + PyZone.has_dst], 0
    jne .varies
    mov rax, [rbx + PyZone.ntt]
    cmp rax, 1
    ja .varies
    jb .fixed
    mov r12, [rbx + PyZone.tt]
    mov rax, [r12 + TtInfo.secs]
    cmp rax, [rbx + PyZone.std + TtInfo.secs]
    jne .varies
    mov rdi, [r12 + TtInfo.dstoff]
    mov rsi, [rbx + PyZone.std + TtInfo.dstoff]
    mov edx, PY_EQ
    call obj_richcompare_bool
    ERR_M1 .fail
    test eax, eax
    jz .varies
    mov rdi, [r12 + TtInfo.tzname]
    mov rsi, [rbx + PyZone.std + TtInfo.tzname]
    mov edx, PY_EQ
    call obj_richcompare_bool
    ERR_M1 .fail
    test eax, eax
    jz .varies
.fixed:
    mov qword [rbx + PyZone.fixed], 1
.varies:
    xor ebx, ebx
.out:
    mov rdi, [rbp - ZLD_TMP]
    test rdi, rdi
    jz .no_block
    call ap_free
.no_block:
    mov rdi, [rbp - ZLD_DATA]
    XDECREF_V rdi, rax
    mov rax, rbx
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.not_tuple:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "Invalid data result type: %R"
    mov rdx, rax
    call exc_format
    jmp .fail
.bad_index:
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "Invalid transition index found while reading TZif: %d"
    mov rdx, rax
    call exc_format
    jmp .fail
.no_information:
    SET_EXC exc_ValueError_type, "No time zone information found."
.fail:
    mov rbx, -1
    jmp .out
END_FUNC zi_load

;; zi_summer_times(rdi = a zone being built, rsi = the ttinfos' offsets, r12 =
;;   the ttinfo each transition leads to, r14 = which are summer time, r13 =
;;   zeros) -> nothing; r13 gets what summer time adds to each
;;
;; The file says whether a ttinfo is summer time and not by how much, so it is
;; the difference to a neighbour that is not, and an hour if there is none.
;; ABI: leaf
DEF_FUNC_BARE_LOCAL zi_summer_times
    mov ecx, 1
.transition:
    cmp rcx, [rdi + PyZone.ntrans]
    jae .rest
    mov r8, [r12 + rcx*8]
    cmp qword [r14 + r8*8], 0
    je .next
    cmp qword [r13 + r8*8], 0
    jne .next
    mov r9, [r12 + rcx*8 - 8]
    cmp qword [r14 + r9*8], 0
    jne .look_ahead
    mov rax, [rsi + r8*8]
    sub rax, [rsi + r9*8]
    jnz .found
.look_ahead:
    lea rdx, [r8 + 1]
    cmp rdx, [rdi + PyZone.ntt]
    jae .next
    lea rdx, [rcx + 1]
    cmp rdx, [rdi + PyZone.ntrans]
    jae .next
    mov r9, [r12 + rdx*8]
    cmp qword [r14 + r9*8], 0
    jne .next
    mov rax, [rsi + r8*8]
    sub rax, [rsi + r9*8]
.found:
    mov [r13 + r8*8], rax
.next:
    inc rcx
    jmp .transition
.rest:
    xor ecx, ecx
.ttinfo:
    cmp rcx, [rdi + PyZone.ntt]
    jae .done
    cmp qword [r14 + rcx*8], 0
    je .next_ttinfo
    cmp qword [r13 + rcx*8], 0
    jne .next_ttinfo
    mov qword [r13 + rcx*8], 3600
.next_ttinfo:
    inc rcx
    jmp .ttinfo
.done:
    ret
END_FUNC zi_summer_times

;; zi_wall_times(rdi = a zone being built, rsi = the ttinfos' offsets, r12 =
;;   the ttinfo each transition leads to) -> nothing; fills in .wall
;;
;; On the clock on the wall a transition is at two times, by the old offset
;; and by the new.  With fold 0 the later one counts, with fold 1 the earlier.
;; ABI: leaf
DEF_FUNC_BARE_LOCAL zi_wall_times
    xor ecx, ecx
    xor r8d, r8d                ; ahead of the first, the first ttinfo
.transition:
    cmp rcx, [rdi + PyZone.ntrans]
    jae .done
    mov r9, [r12 + rcx*8]
    mov rax, [rsi + r8*8]
    mov rdx, [rsi + r9*8]
    mov r8, r9
    cmp rax, rdx
    jge .ordered
    xchg rax, rdx
.ordered:
    mov r9, [rdi + PyZone.utc]
    add rax, [r9 + rcx*8]
    add rdx, [r9 + rcx*8]
    mov r9, [rdi + PyZone.wall]
    mov [r9 + rcx*8], rax
    mov r9, [rdi + PyZone.wall + 8]
    mov [r9 + rcx*8], rdx
    inc rcx
    jmp .transition
.done:
    ret
END_FUNC zi_wall_times

;; zi_build(rdi = the type, rsi = a key) -> rax = a new zone, from the file or
;;   the tzdata package
;; Fails: 0
ZBU_KEY   equ 8
ZBU_TYPE  equ 16
ZBU_PATH  equ 24                ; open()'s arguments: the path,
ZBU_MODE  equ 16                ;   and "rb" over the type, done with by then
ZBU_FILE  equ 32
ZBU_EXC   equ 40
ZBU_FRAME equ 48                ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL zi_build, ZBU_FRAME
    push rbx
    push r12
    mov [rbp - ZBU_KEY], rsi
    mov [rbp - ZBU_TYPE], rdi
    xor ebx, ebx
    mov [rbp - ZBU_PATH], rbx
    mov [rbp - ZBU_FILE], rbx
    mov rdi, [rel zi_find_tzfile]
    lea rsi, [rbp - ZBU_KEY]
    mov edx, 1
    call obj_call_n
    ERR_NULL .fail
    mov [rbp - ZBU_PATH], rax
    IS_NONE rax
    jne .alloc
    mov rdi, [rel zi_common]
    mov esi, ZIN_load_tzdata
    lea rdx, [rbp - ZBU_KEY]
    mov ecx, 1
    call zi_call
    ERR_NULL .fail
    mov [rbp - ZBU_FILE], rax
.alloc:
    mov rdi, [rbp - ZBU_TYPE]
    call builtin_sub_alloc
    mov rbx, rax
    cmp qword [rbp - ZBU_FILE], 0
    jne .load
    mov rax, [rel zi_mode]
    mov [rbp - ZBU_MODE], rax
    mov rdi, [rel zi_open]
    lea rsi, [rbp - ZBU_PATH]
    mov edx, 2
    call obj_call_n
    ERR_NULL .fail
    mov [rbp - ZBU_FILE], rax
.load:
    mov rdi, rbx
    mov rsi, [rbp - ZBU_FILE]
    call zi_load                ; err: looked at once the file is closed
    mov r12, rax

    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - ZBU_EXC], rax
    mov qword [gs:ThreadState.current_exception], 0
    mov rdi, [rbp - ZBU_FILE]
    mov esi, ZIN_close
    xor edx, edx
    xor ecx, ecx
    call zi_call
    ERR_NULL .not_closed
    mov rdi, rax
    DECREF_V rdi, rcx
    mov rax, [rbp - ZBU_EXC]
    mov [gs:ThreadState.current_exception], rax
    test r12, r12
    jnz .fail
    mov rax, [rbp - ZBU_KEY]
    INCREF_V rax, rcx
    mov [rbx + PyZone.key], rax
    jmp .out
.not_closed:
    mov rsi, [rbp - ZBU_EXC]
    test rsi, rsi
    jz .fail
    mov rdi, [gs:ThreadState.current_exception]
    call exc_set_context        ; it happened while that one was on its way
    mov rdi, [rbp - ZBU_EXC]
    call obj_decref
.fail:
    mov rdi, rbx
    call obj_decref
    xor ebx, ebx
.out:
    mov rdi, [rbp - ZBU_PATH]
    XDECREF_V rdi, rax
    mov rdi, [rbp - ZBU_FILE]
    XDECREF_V rdi, rax
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC zi_build

;; ############################################################################
;;                       THE CACHES
;; ############################################################################

;; The zones used last, whose weak references must not die: a tuple of key,
;; zone, key, zone, most recent first, that is replaced and never changed, so
;; that comparing keys, which may run anything, happens over one's own.

;; zi_recent_take() -> rax = that tuple, owned, or 0 while there is none
;; Keeps all but rax and rcx.
DEF_FUNC_BARE_LOCAL zi_recent_take
    RT_LOCK_GATED zi_lock
    mov rax, [rel zi_recent]
    test rax, rax
    jz .done
    INCREF_OBJ rax, rcx
.done:
    RT_UNLOCK_GATED zi_lock
    ret
END_FUNC zi_recent_take

;; zi_recent_store(rdi = a tuple, owned, or 0) -> nothing; that is the one now
DEF_FUNC_LOCAL zi_recent_store
    RT_LOCK_GATED zi_lock
    xchg rdi, [rel zi_recent]
    RT_UNLOCK_GATED zi_lock
    call obj_decref
    leave
    ret
END_FUNC zi_recent_store

;; zi_recent_find(rdi = the tuple, or 0, rsi = a key) -> rax = where in it the
;;   pair of that key is, or a number past its end
;; Fails: -1
DEF_FUNC_LOCAL zi_recent_find, 8        ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d
    test rdi, rdi
    jz .none
.pair:
    cmp r13, [rbx + PyTupleObject.ob_size]
    jae .none
    mov rax, [rbx + PyTupleObject.ob_item]
    mov rsi, [rax + r13*8]
    mov rdi, r12
    mov edx, PY_EQ
    call obj_richcompare_bool
    ERR_M1 .out
    test eax, eax
    jnz .found
    add r13, 2
    jmp .pair
.found:
    mov rax, r13
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.none:
    mov eax, 2*ZONE_RECENT
    jmp .out
END_FUNC zi_recent_find

;; zi_recent_put(rdi = the tuple, or 0, rsi = where in it is a pair to leave
;;   out, rdx = a key to have first, or 0, rcx = its zone) -> nothing; stores
;;   what that makes of it
ZRP_SKIP  equ 8
ZRP_KEY   equ 16
ZRP_ZONE  equ 24
ZRP_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL zi_recent_put, ZRP_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - ZRP_SKIP], rsi
    mov [rbp - ZRP_KEY], rdx
    mov [rbp - ZRP_ZONE], rcx
    xor edi, edi
    test rbx, rbx
    jz .counted
    mov rdi, [rbx + PyTupleObject.ob_size]
    lea rax, [rdi - 2]
    cmp rsi, rdi
    cmovb rdi, rax
.counted:
    test rdx, rdx
    jz .sized
    add edi, 2
    mov eax, 2*ZONE_RECENT
    cmp edi, eax
    cmova edi, eax
.sized:
    call tuple_new
    mov r8, [rax + PyTupleObject.ob_size]
    mov r9, [rax + PyTupleObject.ob_item]
    xor edx, edx                ; how many are in
    mov rcx, [rbp - ZRP_KEY]
    test rcx, rcx
    jz .rest
    INCREF_V rcx, rsi
    mov [r9], rcx
    mov rcx, [rbp - ZRP_ZONE]
    INCREF_V rcx, rsi
    mov [r9 + 8], rcx
    mov edx, 2
.rest:
    cmp rdx, r8
    jae .made
    mov r10, [rbx + PyTupleObject.ob_item]
    xor edi, edi                ; how many are looked at
.item:
    cmp rdi, [rbp - ZRP_SKIP]
    jne .keep
    add edi, 2
    cmp rdi, [rbx + PyTupleObject.ob_size]
    jae .made
.keep:
    mov rcx, [r10 + rdi*8]
    INCREF_V rcx, rsi
    mov [r9 + rdx*8], rcx
    mov rcx, [r10 + rdi*8 + 8]
    INCREF_V rcx, rsi
    mov [r9 + rdx*8 + 8], rcx
    add edi, 2
    add edx, 2
    cmp rdx, r8
    jb .item
.made:
    mov rdi, rax
    call zi_recent_store
    pop rbx
    leave
    ret
END_FUNC zi_recent_put

;; zi_new_weak_cache() -> rax = an empty weakref.WeakValueDictionary
;; Fails: 0
DEF_FUNC_LOCAL zi_new_weak_cache, 8     ; + 1 push = 16, 16-aligned
    push rbx
    CSTRING rdi, "weakref"
    CSTRING rsi, "WeakValueDictionary"
    call async_import_attr
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call obj_call_n             ; err: 0 is the answer then
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
END_FUNC zi_new_weak_cache

;; zi_weak_cache(rdi = the type) -> rax = the cache of its zones, owned
;; Fails: 0
DEF_FUNC_LOCAL zi_weak_cache
    IS_TYPE rdi, zoneinfo_type
    jne .subclass
    mov rax, [rel zi_weak]
    INCREF_OBJ rax, rcx
    leave
    ret
.subclass:
    mov rsi, [rel zi_names + ZIN__weak_cache*8]
    call pk_getattr             ; err: 0 is the answer then
    leave
    ret
END_FUNC zi_weak_cache

;; zi_get(rdi = the type, rsi = a key) -> rax = its zone of that name, the one
;;   there is already if there is one
;; Fails: 0
ZGE_KEY    equ 16               ; setdefault()'s arguments
ZGE_ZONE   equ 8
ZGE_RECENT equ 24
ZGE_WEAK   equ 32
ZGE_AT     equ 40
ZGE_FRAME  equ 48               ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL zi_get, ZGE_FRAME
    push rbx
    push r12
    mov r12, rdi
    mov [rbp - ZGE_KEY], rsi
    xor eax, eax
    mov [rbp - ZGE_ZONE], rax
    mov [rbp - ZGE_RECENT], rax
    mov [rbp - ZGE_WEAK], rax
    xor ebx, ebx
    IS_TYPE rdi, zoneinfo_type
    jne .weak                   ; the recent ones are only for the type itself
    call zi_recent_take
    mov [rbp - ZGE_RECENT], rax
    mov rdi, rax
    mov rsi, [rbp - ZGE_KEY]
    call zi_recent_find
    ERR_M1 .out
    mov [rbp - ZGE_AT], rax
    cmp rax, 2*ZONE_RECENT
    jae .weak
    mov rcx, [rbp - ZGE_RECENT]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov rbx, [rcx + rax*8 + 8]
    INCREF_OBJ rbx, rdx
    test rax, rax
    jz .out                     ; it is the first already
    jmp .put

.weak:
    mov rdi, r12
    call zi_weak_cache
    ERR_NULL .out
    mov [rbp - ZGE_WEAK], rax
    mov rdi, rax
    mov esi, ZIN_get
    lea rdx, [rbp - ZGE_KEY]
    mov ecx, 1
    call zi_call
    ERR_NULL .out
    mov rbx, rax
    IS_NONE rax
    jne .found
    xor ebx, ebx
    mov rdi, r12
    mov rsi, [rbp - ZGE_KEY]
    call zi_build
    ERR_NULL .out
    mov [rbp - ZGE_ZONE], rax
    mov rdi, [rbp - ZGE_WEAK]
    mov esi, ZIN_setdefault
    lea rdx, [rbp - ZGE_KEY]
    mov ecx, 2
    call zi_call
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    lea rsi, [rel zoneinfo_type]
    call dt_type_is
    test eax, eax
    jz .found                   ; someone else's _weak_cache
    mov qword [rbx + PyZone.source], ZS_CACHE
.found:
    IS_TYPE r12, zoneinfo_type
    jne .out
    mov qword [rbp - ZGE_AT], 2*ZONE_RECENT
.put:
    mov rdi, [rbp - ZGE_RECENT]
    mov rsi, [rbp - ZGE_AT]
    mov rdx, [rbp - ZGE_KEY]
    mov rcx, rbx
    call zi_recent_put
.out:
    mov rdi, [rbp - ZGE_ZONE]
    call obj_decref
    mov rdi, [rbp - ZGE_RECENT]
    call obj_decref
    mov rdi, [rbp - ZGE_WEAK]
    XDECREF_V rdi, rax
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC zi_get

;; ############################################################################
;;                       ZONEINFO
;; ############################################################################

;; zoneinfo_construct(rdi = type, rsi = arguments, rdx = how many) -> rax = a
;;   zone
;; Fails: 0
ZCO_KEY   equ 8
ZCO_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL zoneinfo_construct, ZCO_FRAME
    push rbx
    mov rbx, rdi
    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rel zi_new_spec]
    lea rcx, [rbp - ZCO_KEY]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, rbx
    mov rsi, [rbp - ZCO_KEY]
    call zi_get                 ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC zoneinfo_construct

;; zoneinfo_new(rdi = args, rsi = how many) -> rax = ZoneInfo.__new__()'s
;;   answer
;; Fails: 0
DEF_FUNC_LOCAL zoneinfo_new
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel zoneinfo_type]
    call new_check_class
    ERR_NULL .out
    mov rdi, rax
    lea rsi, [rbx + ARG1]
    lea rdx, [r12 - 1]
    call zoneinfo_construct     ; err: 0 is the answer then
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC zoneinfo_new

;; zoneinfo_dealloc(rdi = a zone) -> nothing
DEF_FUNC_LOCAL zoneinfo_dealloc
    push rbx
    push r12
    mov rbx, rdi
    mov rdi, [rbx + PyZone.utc]
    call ap_free
    mov rdi, [rbx + PyZone.ttx]
    call ap_free
    mov r12, [rbx + PyZone.ntt]
    shl r12, TTINFO_SHIFT
.ttinfo:
    sub r12, TtInfo_size
    js .ttinfos_done
    mov rdi, [rbx + PyZone.tt]
    add rdi, r12
    call zi_drop_ttinfo
    jmp .ttinfo
.ttinfos_done:
    mov rdi, [rbx + PyZone.tt]
    call ap_free
    lea rdi, [rbx + PyZone.std]
    call zi_drop_ttinfo
    lea rdi, [rbx + PyZone.dst]
    call zi_drop_ttinfo
    mov rdi, rbx
    call zoneinfo_clear
    mov rdi, rbx
    call gc_dealloc
    pop r12
    pop rbx
    leave
    ret
END_FUNC zoneinfo_dealloc

;; zoneinfo_clear(rdi = a zone) -> eax = 0
DEF_FUNC_LOCAL zoneinfo_clear, 8        ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    xor edi, edi
    xchg rdi, [rbx + PyZone.key]
    XDECREF_V rdi, rax
    xor edi, edi
    xchg rdi, [rbx + PyZone.file_repr]
    call obj_decref
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC zoneinfo_clear

;; zoneinfo_traverse(rdi = a zone, r14 = visit) -> eax = 0
;; Only an instance of a subclass is tracked.
DEF_FUNC_LOCAL zoneinfo_traverse, 8     ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyZone.key]
    VISIT_V rdi, rax
    mov rdi, rbx
    mov esi, PyZone_size
    call gc_visit_subclass
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC zoneinfo_traverse

;; zoneinfo_repr(rdi = a zone) -> rax = str
;; Fails: 0
ZRE_ARGS  equ 16
ZRE_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL zoneinfo_repr, ZRE_FRAME
    mov rax, [rdi + PyObject.ob_type]
    mov [rbp - ZRE_ARGS], rax
    mov rcx, [rdi + PyZone.key]
    mov rdx, [rdi + PyZone.file_repr]
    lea rsi, [rbp - ZRE_ARGS]
    CSTRING rdi, "%N(key=%R)"
    test rcx, rcx
    jz .from_file
    IS_NONE rcx
    jne .named
.from_file:
    CSTRING rdi, "%N.from_file(%S)"
    mov rcx, rdx
.named:
    mov [rbp - ZRE_ARGS + 8], rcx
    call str_vformat            ; err: 0 is the answer then
    leave
    ret
END_FUNC zoneinfo_repr

;; zoneinfo_str(rdi = a zone) -> rax = its key, or failing that its repr
;; Fails: 0
DEF_FUNC_LOCAL zoneinfo_str
    mov rax, [rdi + PyZone.key]
    IS_NONE rax
    je .repr
    INCREF_V rax, rcx
    leave
    ret
.repr:
    leave
    jmp zoneinfo_repr
END_FUNC zoneinfo_str

%macro ZI_ASKED 2               ; %1 = the method, %2 = the field it gives
;; zi_method_%1(rdi = args, rsi = how many) -> rax = what the zone says for a
;;   datetime
;; Fails: 0
DEF_FUNC_LOCAL zi_method_%1, ZAS_FRAME
    mov [rbp - ZAS_ARGS], rdi
    add rdi, 8
    dec rsi
    lea rdx, [rel zi_%1_spec]
    lea rcx, [rbp - ZAS_DT]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - ZAS_ARGS]
    mov rdi, [rdi]
    mov rsi, [rbp - ZAS_DT]
    call zi_find
    ERR_NULL .out
    mov rax, [rax + TtInfo.%2]
    INCREF_V rax, rcx
.out:
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC zi_method_%1
%endmacro
ZAS_DT    equ 8
ZAS_ARGS  equ 16
ZAS_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
ZI_ASKED utcoffset, utcoff
ZI_ASKED dst, dstoff
ZI_ASKED tzname, tzname

;; zi_method_fromutc(rdi = args) -> rax = the local time of a datetime in UTC
;; Fails: 0
ZFU_TS    equ LocalTs_size
ZFU_ARGS  equ 32
ZFU_FRAME equ 40                ; + 3 pushes = 64, 16-aligned
DEF_FUNC_LOCAL zi_method_fromutc, ZFU_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - ZFU_ARGS], rdi
    mov rbx, [rdi]
    mov rdi, [rdi + ARG1]
    lea rsi, [rel datetime_type]
    call dt_type_is
    test eax, eax
    jz .not_datetime
    mov rdi, [rbp - ZFU_ARGS]
    mov rdi, [rdi + ARG1]
    cmp [rdi + PyDt.tzinfo], rbx
    jne .not_self
    lea rsi, [rbp - ZFU_TS]
    call zi_local_ts
    ERR_M1 .fail

    xor r13d, r13d              ; the fold
    mov rdx, [rbp - ZFU_TS + LocalTs.ts]
    mov rdi, [rbx + PyZone.utc]
    mov rsi, [rbx + PyZone.ntrans]
    test rsi, rsi
    jz .after
    cmp rdx, [rdi]
    jge .not_before
    mov r12, [rbx + PyZone.before]
    jmp .found
.not_before:
    cmp rdx, [rdi + rsi*8 - 8]
    jg .after
    call zi_bisect
    mov rsi, rax
    mov rcx, [rbx + PyZone.ttx]
    mov r12, [rcx + rsi*8 - 8]
    call zi_back_by             ; was the transition less ago than that?
    mov rdi, [rbx + PyZone.utc]
    mov rdx, [rbp - ZFU_TS + LocalTs.ts]
    sub rdx, [rdi + rsi*8 - 8]
    cmp rax, rdx
    setg r13b
    jmp .found
.after:
    mov rdi, rbx
    lea rsi, [rbp - ZFU_TS]
    call zi_after_utc
    mov r12, rax
    mov r13d, edx
    ; Right after the last transition what came before it is not in the rules.
    mov rsi, [rbx + PyZone.ntrans]
    test rsi, rsi
    jz .found
    call zi_back_by
    test rax, rax
    jle .found
    mov rdi, [rbx + PyZone.utc]
    add rax, [rdi + rsi*8 - 8]
    cmp [rbp - ZFU_TS + LocalTs.ts], rax
    jge .found
    mov r13d, 1
.found:
    mov rdi, [rbp - ZFU_ARGS]
    mov rdi, [rdi + ARG1]
    mov rsi, [r12 + TtInfo.utcoff]
    mov rcx, [rdi + PyObject.ob_type]
    IS_TYPE rcx, datetime_type
    jne .subclass
    mov edx, 1
    call datetime_shift
    ERR_NULL .fail
    mov [rax + PyDt.fold], r13b
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret

.subclass:
    mov rcx, [rcx + PyTypeObject.tp_as_number]
    call [rcx + PyNumberMethods.nb_add]     ; its own __add__, if it has one
    ERR_NULL .fail
    test r13d, r13d
    jz .out
    mov rbx, rax
    mov rdi, rax
    mov rsi, [rel zi_names + ZIN_replace*8]
    call pk_getattr             ; err: looked at once the sum is released
    mov rdi, rbx
    mov rbx, rax
    DECREF_V rdi, rcx
    test rbx, rbx
    jz .fail
    mov rax, V_INT(1)
    mov [rbp - ZFU_TS], rax
    mov rax, [rel zi_fold_keyword]
    mov [gs:ThreadState.kw_names_pending], rax
    mov rdi, rbx
    lea rsi, [rbp - ZFU_TS]
    mov edx, 1
    call obj_call_n             ; err: 0 is the answer then
    mov rdi, rbx
    mov rbx, rax
    DECREF_V rdi, rcx
    mov rax, rbx
    jmp .out

.not_datetime:
    SET_EXC exc_TypeError_type, "fromutc: argument must be a datetime"
    jmp .fail
.not_self:
    SET_EXC exc_ValueError_type, "fromutc: dt.tzinfo is not self"
.fail:
    RET_NULL
    jmp .out
END_FUNC zi_method_fromutc

;; zi_back_by(rbx = a zone, rsi = the number of a transition, from 1, r12 = the
;;   TtInfo * after it) -> rax = by how much it puts the clocks back, or less
;;   than 0 if it puts them on; keeps rsi
;; ABI: leaf
DEF_FUNC_BARE_LOCAL zi_back_by
    mov rax, [rbx + PyZone.before]
    cmp rsi, 2
    jb .have
    mov rax, [rbx + PyZone.ttx]
    mov rax, [rax + rsi*8 - 16]
.have:
    mov rax, [rax + TtInfo.secs]
    sub rax, [r12 + TtInfo.secs]
    ret
END_FUNC zi_back_by

;; zi_method_reduce(rdi = args) -> rax = (_unpickle, (key, from the cache?))
;; Fails: 0
DEF_FUNC_LOCAL zi_method_reduce
    push rbx
    push r12
    mov rbx, [rdi]
    cmp qword [rbx + PyZone.source], ZS_FILE
    je .from_file
    mov rdi, rbx
    mov rsi, [rel zi_names + ZIN__unpickle*8]
    call pk_getattr
    ERR_NULL .out
    push rax
    push rax
    mov edi, 2
    call tuple_new
    mov r12, rax
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rax, [rbx + PyZone.key]
    INCREF_V rax, rcx
    mov [rdx], rax
    mov rax, V_INT(0)
    add rax, [rbx + PyZone.source]
    mov [rdx + 8], rax
    mov edi, 2
    call tuple_new
    mov rdx, [rax + PyTupleObject.ob_item]
    pop rcx
    pop rcx
    mov [rdx], rcx
    mov [rdx + 8], r12
.out:
    pop r12
    pop rbx
    leave
    ret
.from_file:
    CSTRING rdi, "pickle"
    CSTRING rsi, "PicklingError"
    call async_import_attr
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    CSTRING rsi, "Cannot pickle a ZoneInfo file from a file stream."
    call exc_format
    mov rdi, rbx
    call obj_decref
    RET_NULL
    jmp .out
END_FUNC zi_method_reduce

;; zi_c_unpickle(rdi = args, the class first, rsi = how many) -> rax = the zone
;;   of a key, the cached one or one of its own
;; Fails: 0
ZUP_FROM  equ 8                 ; whether it is the cached one
ZUP_KEY   equ 16
ZUP_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL zi_c_unpickle, ZUP_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rel zi_unpickle_spec]
    lea rcx, [rbp - ZUP_KEY]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - ZUP_FROM]
    call obj_as_c_long          ; err: told by rdx
    test rdx, rdx
    jnz .fail
    mov rdi, rbx
    mov rsi, [rbp - ZUP_KEY]
    test al, al
    jz .its_own
    call zi_get                 ; err: 0 is the answer then
    jmp .out
.its_own:
    call zi_build               ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC zi_c_unpickle

;; zi_c_no_cache(rdi = args, the class first, rsi = how many) -> rax = a new
;;   zone that no cache knows
;; Fails: 0
ZNC_KEY   equ 8
ZNC_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL zi_c_no_cache, ZNC_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rel zi_no_cache_spec]
    lea rcx, [rbp - ZNC_KEY]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, rbx
    mov rsi, [rbp - ZNC_KEY]
    call zi_build               ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC zi_c_no_cache

;; zi_c_from_file(rdi = args, the class first, rsi = how many) -> rax = the
;;   zone an open file describes
;; Fails: 0
ZFF_KEY   equ 8
ZFF_FILE  equ 16
ZFF_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL zi_c_from_file, ZFF_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rel zi_from_file_spec]
    lea rcx, [rbp - ZFF_FILE]
    call clinic_bind
    ERR_M1 .no_zone
    cmp qword [rbp - ZFF_KEY], 0
    jne .have_key
    LOAD_NONE rax
    mov [rbp - ZFF_KEY], rax
.have_key:
    mov rdi, rbx
    call builtin_sub_alloc
    mov rbx, rax
    CSTRING rdi, "%R"
    lea rsi, [rbp - ZFF_FILE]
    call str_vformat
    ERR_NULL .fail
    mov [rbx + PyZone.file_repr], rax
    mov rdi, rbx
    mov rsi, [rbp - ZFF_FILE]
    call zi_load
    ERR_M1 .fail
    mov qword [rbx + PyZone.source], ZS_FILE
    mov rax, [rbp - ZFF_KEY]
    INCREF_V rax, rcx
    mov [rbx + PyZone.key], rax
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
.fail:
    mov rdi, rbx
    call obj_decref
.no_zone:
    RET_NULL
    jmp .out
END_FUNC zi_c_from_file

;; zi_c_clear_cache(rdi = args, the class first, rsi = how many) -> rax = None
;; Fails: 0
ZCC_NONE  equ 8                 ; pop()'s arguments: a key,
ZCC_KEY   equ 16                ;   and None
ZCC_KEYS  equ 24                ; the keys to clear, borrowed and then owned
ZCC_WEAK  equ 32
ZCC_FRAME equ 32                ; + 4 pushes = 64, 16-aligned
DEF_FUNC_LOCAL zi_c_clear_cache, ZCC_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov r12, [rdi]
    xor eax, eax
    mov [rbp - ZCC_WEAK], rax
    add rdi, 8
    dec rsi
    lea rdx, [rel zi_clear_cache_spec]
    lea rcx, [rbp - ZCC_KEYS]
    call clinic_bind
    mov r13, [rbp - ZCC_KEYS]
    mov qword [rbp - ZCC_KEYS], 0
    ERR_M1 .fail
    mov rdi, r12
    call zi_weak_cache
    ERR_NULL .fail
    mov [rbp - ZCC_WEAK], rax
    test r13, r13
    jz .all
    IS_NONE r13
    je .all
    mov rdi, r13
    call tuple_from_iterable
    ERR_NULL .fail
    mov [rbp - ZCC_KEYS], rax
    LOAD_NONE rax
    mov [rbp - ZCC_NONE], rax
    xor r13d, r13d
.key:
    mov rax, [rbp - ZCC_KEYS]
    cmp r13, [rax + PyTupleObject.ob_size]
    jae .ok
    mov rax, [rax + PyTupleObject.ob_item]
    mov rax, [rax + r13*8]
    mov [rbp - ZCC_KEY], rax
    IS_TYPE r12, zoneinfo_type
    jne .weak
    call zi_recent_take
    mov r14, rax
    mov rdi, rax
    mov rsi, [rbp - ZCC_KEY]
    call zi_recent_find         ; err: looked at once the tuple is released
    mov rbx, rax
    cmp rax, 2*ZONE_RECENT
    jae .not_recent
    mov rdi, r14
    mov rsi, rax
    xor edx, edx
    xor ecx, ecx
    call zi_recent_put
.not_recent:
    mov rdi, r14
    call obj_decref
    cmp rbx, -1
    je .fail
.weak:
    mov rdi, [rbp - ZCC_WEAK]
    mov esi, ZIN_pop
    lea rdx, [rbp - ZCC_KEY]
    mov ecx, 2
    call zi_call
    ERR_NULL .fail
    mov rdi, rax
    DECREF_V rdi, rcx
    inc r13
    jmp .key
.all:
    mov rdi, [rbp - ZCC_WEAK]
    mov esi, ZIN_clear
    xor edx, edx
    xor ecx, ecx
    call zi_call                ; err: the rest is cleared all the same
    mov r13, rax
    IS_TYPE r12, zoneinfo_type
    jne .all_cleared
    xor edi, edi
    call zi_recent_store
.all_cleared:
    test r13, r13
    jz .fail
    mov rdi, r13
    DECREF_V rdi, rcx
.ok:
    LOAD_NONE rbx
.out:
    mov rdi, [rbp - ZCC_KEYS]
    call obj_decref
    mov rdi, [rbp - ZCC_WEAK]
    XDECREF_V rdi, rax
    mov rax, rbx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor ebx, ebx
    jmp .out
END_FUNC zi_c_clear_cache

;; zi_c_init_subclass(rdi = args, the class first) -> rax = None; a class has
;;   a cache of its own
;; Fails: 0
ZIS_CLASS equ 24                ; setattr()'s arguments
ZIS_NAME  equ 16
ZIS_CACHE equ 8
ZIS_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL zi_c_init_subclass, ZIS_FRAME
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rax, [rdi]
    mov [rbp - ZIS_CLASS], rax
    mov rax, [rel zi_names + ZIN__weak_cache*8]
    mov [rbp - ZIS_NAME], rax
    call zi_new_weak_cache
    ERR_NULL .out
    mov [rbp - ZIS_CACHE], rax
    lea rdi, [rbp - ZIS_CLASS]
    mov esi, 3
    call builtin_setattr        ; err: 0 is the answer then
    mov rdi, [rbp - ZIS_CACHE]
    mov [rbp - ZIS_CACHE], rax
    DECREF_V rdi, rcx
    mov rax, [rbp - ZIS_CACHE]
.out:
    leave
    ret
END_FUNC zi_c_init_subclass

;; ############################################################################
;;                       THE MODULE
;; ############################################################################

;; zi_init_type() -> nothing; interns the names and fills in the type's dict
DEF_FUNC_LOCAL zi_init_type, 8          ; + 1 push = 16, 16-aligned
    push rbx
    mov ebx, ZIN_COUNT - 1
.name:
    lea rax, [rel zi_name_text]
    mov rdi, [rax + rbx*8]
    call str_intern_cstr
    lea rcx, [rel zi_names]
    mov [rcx + rbx*8], rax
    dec ebx
    jns .name
    CSTRING rdi, "rb"
    call str_from_cstr_heap
    mov [rel zi_mode], rax
    mov edi, 1
    call tuple_new
    mov [rel zi_fold_keyword], rax
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rel zi_names + ZIN_fold*8]
    INCREF_OBJ rdx, rsi
    mov [rcx], rdx
    call dict_new
    mov [rel zi_deltas], rax

    call dict_new
    mov rbx, rax
    mov rdi, rax
    lea rsi, [rel zoneinfo_new]
    call add_new_staticmethod
    ADD_CLASSMETHOD_N zi_n_clear_cache, zi_c_clear_cache, 1, BUILTIN_MAX_KW(2)
    ADD_CLASSMETHOD_N zi_n_no_cache, zi_c_no_cache, 1, BUILTIN_MAX_KW(40)
    ADD_CLASSMETHOD_N zi_n_from_file, zi_c_from_file, 1, BUILTIN_MAX_KW(40)
    ADD_CLASSMETHOD_N zi_n_unpickle, zi_c_unpickle, 1, BUILTIN_MAX_KW(40)
    ADD_CLASSMETHOD_N zi_n_init_subclass, zi_c_init_subclass, 1, BUILTIN_MAX_KW(40)
    ADD_FN_NK zi_n_utcoffset, zi_method_utcoffset, 1, 40
    ADD_FN_NK zi_n_dst, zi_method_dst, 1, 40
    ADD_FN_NK zi_n_tzname, zi_method_tzname, 1, 40
    ADD_FN_N zi_n_fromutc, zi_method_fromutc, 2, 2
    ADD_FN_N mn___reduce__, zi_method_reduce, 1, 1
    ADD_DUNDER mn___repr__, zoneinfo_method_repr, 1
    ADD_DUNDER mn___str__, zoneinfo_method_str, 1
    ADD_FN_N mn___getattribute__, object_method_getattribute, 2, 2
    mov rdi, rbx
    lea rsi, [rel zi_n_key]
    mov edx, PyZone.key
    lea rcx, [rel zoneinfo_type]
    mov r8d, MD_OBJECT_RO
    call dict_add_member
    CSTRING rdi, "__module__"
    CSTRING rsi, "zoneinfo"
    mov rdx, rbx
    call core_publish_str
    lea rdi, [rel zoneinfo_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
    pop rbx
    leave
    ret
END_FUNC zi_init_type

;; zoneinfo_module_create() -> rax = the _zoneinfo module
;; Fails: 0
;;
;; Making it again starts over with empty caches, and with the zoneinfo that
;; is in sys.modules by then.  What it looked at before is not released: a
;; thread may be in the middle of it.
DEF_FUNC zoneinfo_module_create
    push rbx
    push r12
    CSTRING rdi, "_datetime"
    call async_import           ; whose types these build on
    ERR_NULL .out
    mov rdi, rax
    call obj_decref
    cmp qword [rel zi_deltas], 0
    jne .type_ready
    call zi_init_type
.type_ready:
    CSTRING rdi, "zoneinfo._tzpath"
    CSTRING rsi, "find_tzfile"
    call async_import_attr
    ERR_NULL .out
    mov [rel zi_find_tzfile], rax
    CSTRING rdi, "io"
    CSTRING rsi, "open"
    call async_import_attr
    ERR_NULL .out
    mov [rel zi_open], rax
    CSTRING rdi, "zoneinfo._common"
    call async_import
    ERR_NULL .out
    mov [rel zi_common], rax
    call zi_new_weak_cache
    ERR_NULL .out
    mov [rel zi_weak], rax
    xor edi, edi
    call zi_recent_store

    call dict_new
    mov rbx, rax
    CSTRING rdi, "ZoneInfo"
    lea rsi, [rel zoneinfo_type]
    mov rdx, rbx
    call core_publish
    CSTRING rdi, "__doc__"
    CSTRING rsi, "C implementation of the zoneinfo module"
    mov rdx, rbx
    call core_publish_str
    CSTRING rdi, "_zoneinfo"
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rax
    mov rsi, rbx
    call module_new
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC zoneinfo_module_create

section .rodata
CLINIC_SPEC zi_new_spec, "", 0, 1, 1, 1, "key"
CLINIC_SPEC zi_no_cache_spec, "no_cache", 0, 1, 1, 1, "key"
CLINIC_SPEC zi_from_file_spec, "from_file", 1, 1, 2, 2, "key"
CLINIC_SPEC zi_clear_cache_spec, "clear_cache", 0, 0, 0, 0, "only_keys"
CLINIC_SPEC zi_unpickle_spec, "_unpickle", 2, 2, 2, 2
CLINIC_SPEC zi_utcoffset_spec, "utcoffset", 1, 1, 1, 1
CLINIC_SPEC zi_dst_spec, "dst", 1, 1, 1, 1
CLINIC_SPEC zi_tzname_spec, "tzname", 1, 1, 1, 1
zi_tp_name:         db "zoneinfo.ZoneInfo", 0
zi_n_clear_cache:   db "clear_cache", 0
zi_n_no_cache:      db "no_cache", 0
zi_n_from_file:     db "from_file", 0
zi_n_unpickle:      db "_unpickle", 0
zi_n_init_subclass: db "__init_subclass__", 0
zi_n_utcoffset:     db "utcoffset", 0
zi_n_dst:           db "dst", 0
zi_n_tzname:        db "tzname", 0
zi_n_fromutc:       db "fromutc", 0
zi_n_key:           db "key", 0

%macro ZI_TEXT 1-*
    %rep %0
        %%n_%1: db %str(%1), 0
        %rotate 1
    %endrep
align 8
zi_name_text:
    %rep %0
        dq %%n_%1
        %rotate 1
    %endrep
%endmacro
ZI_TEXT ZI_NAME_LIST

section .data
DT_TYPE zoneinfo_type, zi_tp_name, PyZone_size, zoneinfo_dealloc, zoneinfo_repr, zoneinfo_str, 0, 0, zoneinfo_construct, 0, tzinfo_type, TYPE_FLAG_BASETYPE, zoneinfo_traverse, zoneinfo_clear

align 8
zi_no_ttinfo:                   ; a zone that cannot say without a datetime
istruc TtInfo
    at TtInfo.utcoff, dq none_singleton
    at TtInfo.dstoff, dq none_singleton
    at TtInfo.tzname, dq none_singleton
iend

section .bss
alignb 8
zi_names:        resq ZIN_COUNT
zi_mode:         resq 1         ; "rb"
zi_fold_keyword: resq 1         ; ("fold",)
zi_deltas:       resq 1         ; seconds -> the timedelta of them
zi_find_tzfile:  resq 1         ; zoneinfo._tzpath.find_tzfile
zi_open:         resq 1         ; io.open
zi_common:       resq 1         ; zoneinfo._common
zi_weak:         resq 1         ; a key -> ZoneInfo's zone of it, while it lives
zi_recent:       resq 1
zi_lock:         resd 1         ; held over reading or replacing zi_recent
