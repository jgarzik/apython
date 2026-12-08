; multiprocessing.asm - the native `_multiprocessing` module.
;
; Implements CPython's Modules/_multiprocessing/multiprocessing.c and
; semaphore.c on Linux x86-64:
;   - SemLock (native GC-tracked PyTypeObject over POSIX named semaphores)
;   - sem_unlink(name)
;   - flags = {'HAVE_SEM_OPEN': 1, 'HAVE_SEM_TIMEDWAIT': 1}
;
; Blocking waits (sem_wait / sem_clockwait) detach from STW safepoints via
; ALLOW_THREADS_BEGIN/END and retry on EINTR after running pending signal
; handlers.  Per-object leaf locks (OBJ_LOCK) guard count/last_tid updates so
; same-process multi-threaded SemLock use is safe under free-threading.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "attach.inc"
%include "sync.inc"
%include "errno.inc"


extern add_new_staticmethod
extern ap_strlen
extern bool_false
extern bool_true
extern builtin_func_new
extern classmethod_descriptor_type
extern dict_new
extern dict_set_str
extern exc_AssertionError_type
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern getset_descr_new
extern int_fits_i64
extern int_is_integer
extern math_bind_kw_named
extern math_to_double
extern module_new
extern obj_as_index
extern obj_decref
extern obj_is_true
extern set_exception
extern set_oserror
extern signal_run_pending
extern str_from_cstr_heap
extern str_type
extern type_is_subtype
extern type_stamp_methods
extern type_type

extern sem_open
extern sem_close
extern sem_unlink
extern sem_trywait
extern sem_wait
extern sem_clockwait
extern sem_post
extern sem_getvalue
extern clock_gettime
extern __errno_location

RECURSIVE_MUTEX equ 0
SEMAPHORE       equ 1
SEM_VALUE_MAX   equ 0x7fffffff
O_CREAT_EXCL    equ 0x000000c0          ; O_CREAT (0x40) | O_EXCL (0x80)
SEM_OPEN_MODE   equ 0o600
CLOCK_MONOTONIC equ 1
NS_PER_SEC      equ 1000000000

struc PySemLockObject
    OB_HEAD
    .sl_handle:     resq 1              ; +24  sem_t* (0 = SEM_FAILED)
    .sl_last_tid:   resq 1              ; +32  owner ts_tid
    .sl_count:      resq 1              ; +40  net acquire count in this process
    .sl_maxvalue:   resq 1              ; +48  max semaphore value
    .sl_kind:       resq 1              ; +56  0 = RECURSIVE_MUTEX, 1 = SEMAPHORE
    .sl_name:       resq 1              ; +64  owned PyStrObject*, or 0
endstruc

section .text

;; ============================================================================
;; mp_str_arg(rdi = Value) -> rax = borrowed PyStrObject*, or 0 on error
;; Validates str (or subclass) and rejects embedded NUL bytes.
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL mp_str_arg, 8            ; + 1 push = 16-aligned
    push rbx
    V_TEST_PTR rdi, rax
    ja .bad_type
    mov rbx, rdi
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .check_nul
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_type
.check_nul:
    lea rdi, [rbx + PyStrObject.data]
    call ap_strlen
    cmp rax, [rbx + PyStrObject.ob_size]
    jne .bad_nul
    mov rax, rbx
    pop rbx
    leave
    ret
.bad_type:
    FAIL exc_TypeError_type, "argument must be str", .fail
.bad_nul:
    FAIL exc_ValueError_type, "embedded null character", .fail
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC mp_str_arg

;; ============================================================================
;; mp_int_arg(rdi = Value) -> rax = int64
;; Fails: -1
;; ============================================================================
MIA_S1    equ 16            ; spill slots, by nesting depth
MIA_FRAME equ 32            ; 8 + 16 slots + 8 pad, + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL mp_int_arg, MIA_FRAME
    mov [rbp - MIA_S1], rdi
    call int_is_integer
    test eax, eax
    jz .bad
    mov rdi, [rbp - MIA_S1]
    call int_fits_i64
    test eax, eax
    jz .range
    mov rdi, [rbp - MIA_S1]
    call obj_as_index
    ERR_M1 .fail
    leave
    ret
.range:
    FAIL exc_OverflowError_type, "Python int too large to convert to C long", .fail
.bad:
    SET_EXC exc_TypeError_type, "an integer is required"
.fail:
    mov rax, -1
    leave
    ret
END_FUNC mp_int_arg

;; ============================================================================
;; mp_cint_arg(rdi = Value) -> rax = sign-extended int32
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL mp_cint_arg, MIA_FRAME
    mov [rbp - MIA_S1], rdi
    call int_is_integer
    test eax, eax
    jz .bad
    mov rdi, [rbp - MIA_S1]
    call int_fits_i64
    test eax, eax
    jz .range
    mov rdi, [rbp - MIA_S1]
    call obj_as_index
    ERR_M1 .fail
    movsxd rcx, eax
    cmp rax, rcx
    jne .range
    leave
    ret
.range:
    FAIL exc_OverflowError_type, "Python int too large to convert to C int", .fail
.bad:
    SET_EXC exc_TypeError_type, "an integer is required"
.fail:
    mov rax, -1
    leave
    ret
END_FUNC mp_cint_arg

;; ============================================================================
;; mp_check_self(rdi = Value) -> rax = PySemLockObject*, or 0 on error
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL mp_check_self, 8         ; + 1 push = 16-aligned
    push rbx
    V_TEST_PTR rdi, rax
    ja .bad
    mov rbx, rdi
    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rel semlock_type]
    cmp rdi, rsi
    je .ok
    call type_is_subtype
    test eax, eax
    jz .bad
.ok:
    mov rax, rbx
    pop rbx
    leave
    ret
.bad:
    FAIL exc_TypeError_type, "descriptor requires a '_multiprocessing.SemLock' object", .fail
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC mp_check_self

;; ============================================================================
;; semlock_alloc(rdi = cls, rsi = handle, rdx = kind, rcx = maxvalue,
;;               r8 = PyStrObject* name or 0) -> rax = PySemLockObject* or 0
;; Takes a new reference on name (if non-NULL) and heaptype cls.
;; Fails: 0
;; ============================================================================
SAL_CLS    equ 8
SAL_HANDLE equ 16
SAL_KIND   equ 24
SAL_MAXVAL equ 32
SAL_NAME   equ 40
SAL_FRAME  equ 48                       ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL semlock_alloc, SAL_FRAME
    mov [rbp - SAL_CLS], rdi
    mov [rbp - SAL_HANDLE], rsi
    mov [rbp - SAL_KIND], rdx
    mov [rbp - SAL_MAXVAL], rcx
    mov [rbp - SAL_NAME], r8

    mov rsi, rdi
    mov rdi, [rsi + PyTypeObject.tp_basicsize]
    cmp rdi, PySemLockObject_size
    jae .size_ok
    mov rdi, PySemLockObject_size
.size_ok:
    push rdi
    sub rsp, 8
    call gc_alloc
    add rsp, 8
    pop r8                              ; allocated size
    test rax, rax
    jz .fail

    ; Zero any subclass tail slots (__dict__, __slots__) past PySemLockObject_size
    mov rdx, PySemLockObject_size
.zero_tail:
    cmp rdx, r8
    jae .zero_done
    mov qword [rax + rdx], 0
    add rdx, 8
    jmp .zero_tail
.zero_done:

    mov rcx, [rbp - SAL_HANDLE]
    mov [rax + PySemLockObject.sl_handle], rcx
    mov qword [rax + PySemLockObject.sl_last_tid], 0
    mov qword [rax + PySemLockObject.sl_count], 0
    mov rcx, [rbp - SAL_MAXVAL]
    mov [rax + PySemLockObject.sl_maxvalue], rcx
    mov rcx, [rbp - SAL_KIND]
    mov [rax + PySemLockObject.sl_kind], rcx
    mov rcx, [rbp - SAL_NAME]
    mov [rax + PySemLockObject.sl_name], rcx
    test rcx, rcx
    jz .no_name_inc
    INCREF rcx
.no_name_inc:
    mov rcx, [rbp - SAL_CLS]
    test dword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .no_cls_inc
    INCREF rcx
.no_cls_inc:
    push rax
    sub rsp, 8
    mov rdi, rax
    call gc_track
    add rsp, 8
    pop rax
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC semlock_alloc

;; ============================================================================
;; semlock_dealloc(rdi = PySemLockObject*) -> void
;; ============================================================================
DEF_FUNC_LOCAL semlock_dealloc, 8       ; + 1 push = 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, rbx
    call semlock_clear
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC semlock_dealloc

;; ============================================================================
;; semlock_traverse(rdi = PySemLockObject*, r14 = visit callback) -> void
;; ============================================================================
DEF_FUNC_LOCAL semlock_traverse, 8      ; + 1 push = 16-aligned
    push rbx
    mov rbx, rdi
    mov rax, [rbx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .done
    VISIT_PTR rax
.done:
    pop rbx
    leave
    ret
END_FUNC semlock_traverse

;; ============================================================================
;; semlock_clear(rdi = PySemLockObject*) -> void
;; Releases SemLock's own resources (sem_close + sl_name).  Called by both
;; semlock_dealloc and descr_sub_dealloc (for Python subclasses).
;; ============================================================================
DEF_FUNC_LOCAL semlock_clear, 8         ; + 1 push = 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PySemLockObject.sl_handle]
    mov qword [rbx + PySemLockObject.sl_handle], 0
    test rdi, rdi
    jz .no_sem
    call sem_close wrt ..plt
.no_sem:
    mov rdi, [rbx + PySemLockObject.sl_name]
    mov qword [rbx + PySemLockObject.sl_name], 0
    XDECREF_V rdi, rax
    pop rbx
    leave
    ret
END_FUNC semlock_clear

;; ============================================================================
;; semlock_type_new(rdi = cls, rsi = args, rdx = nargs) -> rax = obj
;; SemLock(kind, value, maxvalue, name, unlink)
;; ============================================================================
SLN_CLS    equ 8
SLN_ARGS   equ 16
SLN_NPOS   equ 24
SLN_KW4    equ 32                       ; slot 4: unlink
SLN_KW3    equ 40                       ; slot 3: name
SLN_KW2    equ 48                       ; slot 2: maxvalue
SLN_KW1    equ 56                       ; slot 1: value
SLN_KW0    equ 64                       ; slot 0: kind (base of 5-slot array!)
SLN_KIND   equ 72
SLN_VAL    equ 80
SLN_MAXVAL equ 88
SLN_NAME   equ 96
SLN_UNLINK equ 104
SLN_HANDLE equ 112
SLN_ERR    equ 120
SLN_FRAME  equ 120                      ; + 1 push = 128, 16-aligned
DEF_FUNC_LOCAL semlock_type_new, SLN_FRAME
    push rbx
    mov [rbp - SLN_CLS], rdi
    mov [rbp - SLN_ARGS], rsi
    mov [rbp - SLN_NPOS], rdx
    xor eax, eax
    mov [rbp - SLN_KW0], rax
    mov [rbp - SLN_KW1], rax
    mov [rbp - SLN_KW2], rax
    mov [rbp - SLN_KW3], rax
    mov [rbp - SLN_KW4], rax
    mov [rbp - SLN_HANDLE], rax

    ; Validate cls is SemLock or subtype
    lea rsi, [rel semlock_type]
    cmp rdi, rsi
    je .cls_ok
    call type_is_subtype
    test eax, eax
    jz .bad_cls
.cls_ok:
    mov rdi, [rbp - SLN_ARGS]
    mov rsi, [rbp - SLN_NPOS]
    lea rdx, [rel mp_new_kwnames]
    lea rcx, [rbp - SLN_KW0]
    lea r8, [rel mp_n_semlock]
    call math_bind_kw_named
    ERR_M1 .fail
    mov [rbp - SLN_NPOS], rax
    cmp rax, 5
    ja .too_many

    mov rbx, [rbp - SLN_ARGS]
    xor ecx, ecx
.merge:
    cmp rcx, [rbp - SLN_NPOS]
    jae .merge_done
    lea rdx, [rbp - SLN_KW0]
    cmp qword [rdx + rcx*8], 0
    jne .dup_arg
    mov rax, [rbx + rcx*8]
    mov [rdx + rcx*8], rax
    inc rcx
    jmp .merge
.merge_done:

    ; Check all 5 required arguments are present
    cmp qword [rbp - SLN_KW0], 0
    je .missing
    cmp qword [rbp - SLN_KW1], 0
    je .missing
    cmp qword [rbp - SLN_KW2], 0
    je .missing
    cmp qword [rbp - SLN_KW3], 0
    je .missing
    cmp qword [rbp - SLN_KW4], 0
    je .missing

    ; kind (0 or 1)
    mov rdi, [rbp - SLN_KW0]
    call mp_cint_arg
    ERR_M1 .fail
    cmp rax, RECURSIVE_MUTEX
    je .kind_ok
    cmp rax, SEMAPHORE
    jne .bad_kind
.kind_ok:
    mov [rbp - SLN_KIND], rax

    ; value
    mov rdi, [rbp - SLN_KW1]
    call mp_cint_arg
    ERR_M1 .fail
    mov [rbp - SLN_VAL], rax

    ; maxvalue
    mov rdi, [rbp - SLN_KW2]
    call mp_cint_arg
    ERR_M1 .fail
    mov [rbp - SLN_MAXVAL], rax

    ; name (str without embedded NUL)
    mov rdi, [rbp - SLN_KW3]
    call mp_str_arg
    ERR_NULL .fail
    mov [rbp - SLN_NAME], rax

    ; unlink (bool)
    mov rdi, [rbp - SLN_KW4]
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - SLN_UNLINK], rax

    ; sem_open(name, O_CREAT | O_EXCL, 0600, value)
    mov rax, [rbp - SLN_NAME]
    lea rdi, [rax + PyStrObject.data]
    mov esi, O_CREAT_EXCL
    mov edx, SEM_OPEN_MODE
    mov ecx, dword [rbp - SLN_VAL]
    xor eax, eax                        ; variadic ABI: 0 XMM args
    call sem_open wrt ..plt
    test rax, rax
    jz .sem_errno
    mov [rbp - SLN_HANDLE], rax

    cmp qword [rbp - SLN_UNLINK], 0
    je .keep_name
    mov rax, [rbp - SLN_NAME]
    lea rdi, [rax + PyStrObject.data]
    call sem_unlink wrt ..plt
    test eax, eax
    js .unlink_errno
    xor r8d, r8d                        ; unlinked -> self.name is None
    jmp .build_obj

.keep_name:
    mov r8, [rbp - SLN_NAME]

.build_obj:
    mov rdi, [rbp - SLN_CLS]
    mov rsi, [rbp - SLN_HANDLE]
    mov rdx, [rbp - SLN_KIND]
    mov rcx, [rbp - SLN_MAXVAL]
    call semlock_alloc
    ERR_NULL .alloc_fail
    pop rbx
    leave
    ret

.unlink_errno:
    call __errno_location wrt ..plt
    mov eax, [rax]
    mov [rbp - SLN_ERR], eax
    mov rdi, [rbp - SLN_HANDLE]
    call sem_close wrt ..plt
    mov edi, dword [rbp - SLN_ERR]
    xor esi, esi
    call set_oserror
    jmp .fail

.sem_errno:
    call __errno_location wrt ..plt
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    jmp .fail

.alloc_fail:
    mov rdi, [rbp - SLN_HANDLE]
    call sem_close wrt ..plt
    jmp .fail

.bad_cls:
    FAIL exc_TypeError_type, "SemLock.__new__(X): X is not a subtype of SemLock", .fail
.too_many:
    FAIL exc_TypeError_type, "SemLock() takes at most 5 arguments", .fail
.dup_arg:
    FAIL exc_TypeError_type, "SemLock() got multiple values for argument", .fail
.missing:
    FAIL exc_TypeError_type, "SemLock() missing required argument", .fail
.bad_kind:
    FAIL exc_ValueError_type, "unrecognized kind", .fail
.fail:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
END_FUNC semlock_type_new

;; ============================================================================
;; semlock_method_new(rdi = args, rsi = nargs) -> rax = SemLock, or 0 on error
;; Bound to SemLock.__new__ via add_new_staticmethod.
;; ============================================================================
DEF_FUNC_LOCAL semlock_method_new, 16
    test rsi, rsi
    jz .arity
    mov rdx, rsi
    dec rdx
    lea rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call semlock_type_new               ; err: returns 0 with exception pending
    leave
    ret
.arity:
    SET_EXC exc_TypeError_type, "SemLock.__new__(): not enough arguments"
    xor eax, eax
    leave
    ret
END_FUNC semlock_method_new

;; ============================================================================
;; semlock_method_rebuild(rdi = args, rsi = nargs) -> rax = SemLock, or 0 on error
;; @classmethod SemLock._rebuild(cls, handle, kind, maxvalue, name, /)
;; ============================================================================
SLR_CLS    equ 8
SLR_HANDLE equ 16
SLR_KIND   equ 24
SLR_MAXVAL equ 32
SLR_NAME   equ 40
SLR_FRAME  equ 40                       ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL semlock_method_rebuild, SLR_FRAME
    push rbx
    NO_KEYWORDS_RET "_rebuild() takes no keyword arguments", .fail
    cmp rsi, 5
    jne .arity
    mov rbx, rdi

    mov rdi, [rbx]
    mov [rbp - SLR_CLS], rdi
    lea rsi, [rel semlock_type]
    cmp rdi, rsi
    je .cls_ok
    call type_is_subtype
    test eax, eax
    jz .bad_cls
.cls_ok:
    mov rdi, [rbx + ARG1]
    call mp_int_arg
    ERR_M1 .fail
    mov [rbp - SLR_HANDLE], rax

    mov rdi, [rbx + ARG2]
    call mp_cint_arg
    ERR_M1 .fail
    mov [rbp - SLR_KIND], rax

    mov rdi, [rbx + ARG3]
    call mp_cint_arg
    ERR_M1 .fail
    mov [rbp - SLR_MAXVAL], rax

    ; name: str or None
    mov rdi, [rbx + ARG4]
    LOAD_NONE rax
    cmp rdi, rax
    je .name_none
    call mp_str_arg
    ERR_NULL .fail
    mov [rbp - SLR_NAME], rax

    ; Re-open named semaphore in child process: sem_open(name, 0)
    lea rdi, [rax + PyStrObject.data]
    xor esi, esi
    xor eax, eax                        ; variadic ABI: 0 XMM args
    call sem_open wrt ..plt
    test rax, rax
    jz .open_errno
    mov [rbp - SLR_HANDLE], rax
    jmp .build

.name_none:
    mov qword [rbp - SLR_NAME], 0

.build:
    mov rdi, [rbp - SLR_CLS]
    mov rsi, [rbp - SLR_HANDLE]
    mov rdx, [rbp - SLR_KIND]
    mov rcx, [rbp - SLR_MAXVAL]
    mov r8, [rbp - SLR_NAME]
    call semlock_alloc
    ERR_NULL .alloc_fail
    pop rbx
    leave
    ret

.open_errno:
    call __errno_location wrt ..plt
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    jmp .fail

.alloc_fail:
    cmp qword [rbp - SLR_NAME], 0
    je .fail
    mov rdi, [rbp - SLR_HANDLE]
    call sem_close wrt ..plt
    jmp .fail

.bad_cls:
    FAIL exc_TypeError_type, "_rebuild() requires a SemLock subtype", .fail
.arity:
    FAIL exc_TypeError_type, "_rebuild() takes exactly 4 arguments", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC semlock_method_rebuild

;; ============================================================================
;; semlock_method_acquire(rdi = args, rsi = nargs) -> rax = True/False, or 0 on err
;; SemLock.acquire(self, block=True, timeout=None) -> bool
;; ============================================================================
SLA_ARGS   equ 8
SLA_NPOS   equ 16
SLA_KW1    equ 24                       ; slot 1: timeout
SLA_KW0    equ 32                       ; slot 0: block (base of 2-slot array)
SLA_BLOCK  equ 40
SLA_USED   equ 48                       ; 1 if finite deadline active
SLA_TMO    equ 56                       ; double timeout
SLA_TS     equ 72                       ; struct timespec (16 bytes: tv_sec, tv_nsec)
SLA_RES    equ 80                       ; int return code from wait
SLA_ERR    equ 88                       ; int errno from wait
SLA_FRAME  equ 88                       ; + 1 push = 96, 16-aligned
DEF_FUNC_LOCAL semlock_method_acquire, SLA_FRAME
    push rbx
    test rsi, rsi
    jz .arity
    mov rbx, [rdi]                      ; self
    mov [rbp - SLA_ARGS], rdi
    mov qword [rbp - SLA_KW0], 0
    mov qword [rbp - SLA_KW1], 0
    mov qword [rbp - SLA_USED], 0

    ; Validate self
    push rsi
    sub rsp, 8
    mov rdi, rbx
    call mp_check_self
    add rsp, 8
    pop rsi
    ERR_NULL .fail
    mov rbx, rax

    ; Bind optional block/timeout kwargs over args[1..nargs-1]
    mov rdi, [rbp - SLA_ARGS]
    add rdi, 8
    dec rsi
    mov [rbp - SLA_ARGS], rdi
    lea rdx, [rel mp_acq_kwnames]
    lea rcx, [rbp - SLA_KW0]
    lea r8, [rel mp_n_acquire]
    call math_bind_kw_named
    ERR_M1 .fail
    mov [rbp - SLA_NPOS], rax
    cmp rax, 2
    ja .too_many

    mov r8, [rbp - SLA_ARGS]
    xor ecx, ecx
.merge:
    cmp rcx, [rbp - SLA_NPOS]
    jae .merge_done
    lea rdx, [rbp - SLA_KW0]
    cmp qword [rdx + rcx*8], 0
    jne .dup_arg
    mov rax, [r8 + rcx*8]
    mov [rdx + rcx*8], rax
    inc rcx
    jmp .merge
.merge_done:

    ; block (default True)
    mov rdi, [rbp - SLA_KW0]
    test rdi, rdi
    jz .default_block
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - SLA_BLOCK], rax
    jmp .parse_timeout
.default_block:
    mov qword [rbp - SLA_BLOCK], 1

.parse_timeout:
    ; Recursive mutex fast path BEFORE checking timeout?
    ; CPython checks recursive ownership BEFORE parsing timeout!
    cmp qword [rbx + PySemLockObject.sl_kind], RECURSIVE_MUTEX
    jne .check_tmo
    OBJ_LOCK rbx
    cmp qword [rbx + PySemLockObject.sl_count], 0
    jle .not_mine_yet
    mov eax, dword [gs:ThreadState.ts_tid]
    cmp rax, [rbx + PySemLockObject.sl_last_tid]
    jne .not_mine_yet
    inc qword [rbx + PySemLockObject.sl_count]
    OBJ_UNLOCK rbx
    jmp .ret_true
.not_mine_yet:
    OBJ_UNLOCK rbx

.check_tmo:
    mov rdi, [rbp - SLA_KW1]
    test rdi, rdi
    jz .try_fast
    LOAD_NONE rax
    cmp rdi, rax
    je .try_fast

    ; Convert timeout to double
    call math_to_double
    ERR_M1 .fail
    test eax, eax
    jz .bad_tmo
    ; Reject NaN? CPython lets NaN fail or clamp; treat < 0 as 0.0
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jp .tmo_zero                        ; NaN -> 0.0
    jae .tmo_nonneg
.tmo_zero:
    xorpd xmm0, xmm0
.tmo_nonneg:
    ; Cap huge/inf timeouts (> 1e9s) as infinite wait
    ucomisd xmm0, [rel mp_max_timeout]
    jae .try_fast
    movsd [rbp - SLA_TMO], xmm0
    mov qword [rbp - SLA_USED], 1

    ; deadline = clock_gettime(CLOCK_MONOTONIC) + timeout
    mov edi, CLOCK_MONOTONIC
    lea rsi, [rbp - SLA_TS]
    call clock_gettime wrt ..plt
    test eax, eax
    js .clock_errno

    movsd xmm0, [rbp - SLA_TMO]
    cvttsd2si rax, xmm0                 ; whole seconds
    cvtsi2sd xmm1, rax
    subsd xmm0, xmm1                    ; fractional seconds in [0, 1)
    mulsd xmm0, [rel mp_1e9]
    addsd xmm0, [rel mp_half]
    cvttsd2si rdx, xmm0                 ; nanoseconds
    add [rbp - SLA_TS], rax
    add rdx, [rbp - SLA_TS + 8]
.norm_ns:
    cmp rdx, NS_PER_SEC
    jb .norm_done
    sub rdx, NS_PER_SEC
    inc qword [rbp - SLA_TS]
    jmp .norm_ns
.norm_done:
    mov [rbp - SLA_TS + 8], rdx

.try_fast:
    mov rdi, [rbx + PySemLockObject.sl_handle]
    call sem_trywait wrt ..plt
    test eax, eax
    jz .acquired
    call __errno_location wrt ..plt
    mov eax, [rax]
    cmp eax, EINTR
    jne .try_not_eintr
    call signal_run_pending
    test eax, eax
    jz .try_fast
    jmp .fail                           ; signal handler raised

.try_not_eintr:
    cmp eax, EAGAIN
    jne .oserr_eax
    cmp qword [rbp - SLA_BLOCK], 0
    je .ret_false

.wait_loop:
    ALLOW_THREADS_BEGIN
    cmp qword [rbp - SLA_USED], 0
    je .do_wait
    mov rdi, [rbx + PySemLockObject.sl_handle]
    mov esi, CLOCK_MONOTONIC
    lea rdx, [rbp - SLA_TS]
    call sem_clockwait wrt ..plt
    jmp .wait_done
.do_wait:
    mov rdi, [rbx + PySemLockObject.sl_handle]
    call sem_wait wrt ..plt
.wait_done:
    mov dword [rbp - SLA_RES], eax
    mov dword [rbp - SLA_ERR], 0
    test eax, eax
    jz .wait_back
    call __errno_location wrt ..plt
    mov eax, [rax]
    mov dword [rbp - SLA_ERR], eax
.wait_back:
    ALLOW_THREADS_END
    cmp dword [rbp - SLA_RES], 0
    je .acquired
    mov eax, dword [rbp - SLA_ERR]
    cmp eax, EINTR
    jne .wait_not_eintr
    call signal_run_pending
    test eax, eax
    jz .wait_loop
    jmp .fail

.wait_not_eintr:
    cmp eax, ETIMEDOUT
    je .ret_false
    cmp eax, EAGAIN
    je .ret_false
    jmp .oserr_eax

.acquired:
    OBJ_LOCK rbx
    inc qword [rbx + PySemLockObject.sl_count]
    mov eax, dword [gs:ThreadState.ts_tid]
    mov [rbx + PySemLockObject.sl_last_tid], rax
    OBJ_UNLOCK rbx
.ret_true:
    lea rax, [rel bool_true]
    INCREF rax
    pop rbx
    leave
    ret

.ret_false:
    lea rax, [rel bool_false]
    INCREF rax
    pop rbx
    leave
    ret

.clock_errno:
    call __errno_location wrt ..plt
    mov eax, [rax]
.oserr_eax:
    mov edi, eax
    xor esi, esi
    call set_oserror
    jmp .fail

.bad_tmo:
    FAIL exc_TypeError_type, "must be real number", .fail
.too_many:
    FAIL exc_TypeError_type, "acquire() takes at most 2 arguments", .fail
.dup_arg:
    FAIL exc_TypeError_type, "acquire() got multiple values for argument", .fail
.arity:
    FAIL exc_TypeError_type, "acquire() missing self", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC semlock_method_acquire

;; ============================================================================
;; semlock_release_impl(rdi = PySemLockObject*) -> rax = None, or 0 on error
;; Fails: 0
;; ============================================================================
SRL_VAL   equ 8
SRL_FRAME equ 8                         ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL semlock_release_impl, SRL_FRAME
    push rbx
    mov rbx, rdi

    cmp qword [rbx + PySemLockObject.sl_kind], RECURSIVE_MUTEX
    jne .sem_kind

    ; RECURSIVE_MUTEX: verify ownership and decrement count
    OBJ_LOCK rbx
    cmp qword [rbx + PySemLockObject.sl_count], 0
    jle .not_mine
    mov eax, dword [gs:ThreadState.ts_tid]
    cmp rax, [rbx + PySemLockObject.sl_last_tid]
    jne .not_mine
    cmp qword [rbx + PySemLockObject.sl_count], 1
    jle .last_release
    dec qword [rbx + PySemLockObject.sl_count]
    OBJ_UNLOCK rbx
    LOAD_NONE rax
    pop rbx
    leave
    ret

.last_release:
    ; Clear ownership before sem_post so a woken thread cannot race with us.
    mov qword [rbx + PySemLockObject.sl_count], 0
    mov qword [rbx + PySemLockObject.sl_last_tid], 0
    OBJ_UNLOCK rbx
    mov rdi, [rbx + PySemLockObject.sl_handle]
    call sem_post wrt ..plt
    test eax, eax
    js .oserr
    LOAD_NONE rax
    pop rbx
    leave
    ret

.not_mine:
    OBJ_UNLOCK rbx
    FAIL exc_AssertionError_type, "attempt to release recursive lock not owned by thread", .fail

.sem_kind:
    ; SEMAPHORE: check sem_getvalue < maxvalue, then sem_post and --count
    mov rdi, [rbx + PySemLockObject.sl_handle]
    lea rsi, [rbp - SRL_VAL]
    call sem_getvalue wrt ..plt
    test eax, eax
    js .oserr
    movsxd rax, dword [rbp - SRL_VAL]
    cmp rax, [rbx + PySemLockObject.sl_maxvalue]
    jge .too_many
    mov rdi, [rbx + PySemLockObject.sl_handle]
    call sem_post wrt ..plt
    test eax, eax
    js .oserr
    OBJ_LOCK rbx
    dec qword [rbx + PySemLockObject.sl_count]
    OBJ_UNLOCK rbx
    LOAD_NONE rax
    pop rbx
    leave
    ret

.too_many:
    FAIL exc_ValueError_type, "semaphore or lock released too many times", .fail
.oserr:
    call __errno_location wrt ..plt
    mov edi, [rax]
    xor esi, esi
    call set_oserror
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC semlock_release_impl

;; ============================================================================
;; semlock_method_release(rdi = args, rsi = nargs) -> rax = None, or 0 on error
;; ============================================================================
DEF_FUNC_LOCAL semlock_method_release, 16
    NO_KEYWORDS_RET "release() takes no keyword arguments", .fail
    cmp rsi, 1
    jne .arity
    mov rdi, [rdi]
    call mp_check_self
    ERR_NULL .fail
    mov rdi, rax
    call semlock_release_impl           ; err: propagate
    leave
    ret
.arity:
    FAIL exc_TypeError_type, "release() takes no arguments", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC semlock_method_release

;; ============================================================================
;; semlock_method_enter(rdi = args, rsi = nargs) -> rax = True/False, or 0 on error
;; ============================================================================
DEF_FUNC_LOCAL semlock_method_enter, 16
    NO_KEYWORDS_RET "__enter__() takes no keyword arguments", .fail
    cmp rsi, 1
    jne .arity
    call semlock_method_acquire              ; err: propagate
    leave
    ret
.arity:
    FAIL exc_TypeError_type, "__enter__() takes no arguments", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC semlock_method_enter

;; ============================================================================
;; semlock_method_exit(rdi = args, rsi = nargs) -> rax = None, or 0 on error
;; Accepts (self[, exc_type[, exc_val[, exc_tb]]]).
;; ============================================================================
DEF_FUNC_LOCAL semlock_method_exit, 16
    NO_KEYWORDS_RET "__exit__() takes no keyword arguments", .fail
    cmp rsi, 1
    jb .arity
    cmp rsi, 4
    ja .arity
    mov rdi, [rdi]
    call mp_check_self
    ERR_NULL .fail
    mov rdi, rax
    call semlock_release_impl           ; err: propagate
    leave
    ret
.arity:
    FAIL exc_TypeError_type, "__exit__() takes from 0 to 3 positional arguments", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC semlock_method_exit

;; ============================================================================
;; semlock_method_count(rdi = args, rsi = nargs) -> rax = int Value
;; ============================================================================
DEF_FUNC_LOCAL semlock_method_count, 16
    NO_KEYWORDS_RET "_count() takes no keyword arguments", .fail
    cmp rsi, 1
    jne .arity
    mov rdi, [rdi]
    call mp_check_self
    ERR_NULL .fail
    mov rdi, [rax + PySemLockObject.sl_count]
    call val_from_i64
    leave
    ret
.arity:
    FAIL exc_TypeError_type, "_count() takes no arguments", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC semlock_method_count

;; ============================================================================
;; semlock_method_is_mine(rdi = args, rsi = nargs) -> rax = bool Value
;; ============================================================================
DEF_FUNC_LOCAL semlock_method_is_mine, 8     ; + 1 push = 16-aligned
    push rbx
    NO_KEYWORDS_RET "_is_mine() takes no keyword arguments", .fail
    cmp rsi, 1
    jne .arity
    mov rdi, [rdi]
    call mp_check_self
    ERR_NULL .fail
    mov rbx, rax
    OBJ_LOCK rbx
    xor ecx, ecx
    cmp qword [rbx + PySemLockObject.sl_count], 0
    jle .unlocked
    mov eax, dword [gs:ThreadState.ts_tid]
    cmp rax, [rbx + PySemLockObject.sl_last_tid]
    sete cl
.unlocked:
    OBJ_UNLOCK rbx
    lea rax, [rel bool_true]
    lea rdx, [rel bool_false]
    test ecx, ecx
    cmovz rax, rdx
    INCREF rax
    pop rbx
    leave
    ret
.arity:
    FAIL exc_TypeError_type, "_is_mine() takes no arguments", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC semlock_method_is_mine

;; ============================================================================
;; semlock_method_get_value(rdi = args, rsi = nargs) -> rax = int Value
;; ============================================================================
SGV_VAL   equ 8
SGV_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL semlock_method_get_value, SGV_FRAME
    NO_KEYWORDS_RET "_get_value() takes no keyword arguments", .fail
    cmp rsi, 1
    jne .arity
    mov rdi, [rdi]
    call mp_check_self
    ERR_NULL .fail
    mov rdi, [rax + PySemLockObject.sl_handle]
    lea rsi, [rbp - SGV_VAL]
    call sem_getvalue wrt ..plt
    test eax, eax
    js .oserr
    movsxd rdi, dword [rbp - SGV_VAL]
    xor eax, eax
    test rdi, rdi
    cmovs rdi, rax                      ; negative sval -> 0
    call val_from_i64
    leave
    ret
.oserr:
    call __errno_location wrt ..plt
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    jmp .fail
.arity:
    FAIL exc_TypeError_type, "_get_value() takes no arguments", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC semlock_method_get_value

;; ============================================================================
;; semlock_method_is_zero(rdi = args, rsi = nargs) -> rax = bool Value
;; ============================================================================
SIZ_VAL   equ 8
SIZ_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL semlock_method_is_zero, SIZ_FRAME
    NO_KEYWORDS_RET "_is_zero() takes no keyword arguments", .fail
    cmp rsi, 1
    jne .arity
    mov rdi, [rdi]
    call mp_check_self
    ERR_NULL .fail
    mov rdi, [rax + PySemLockObject.sl_handle]
    lea rsi, [rbp - SIZ_VAL]
    call sem_getvalue wrt ..plt
    test eax, eax
    js .oserr
    lea rax, [rel bool_true]
    lea rdx, [rel bool_false]
    cmp dword [rbp - SIZ_VAL], 0
    cmovne rax, rdx
    INCREF rax
    leave
    ret
.oserr:
    call __errno_location wrt ..plt
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    jmp .fail
.arity:
    FAIL exc_TypeError_type, "_is_zero() takes no arguments", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC semlock_method_is_zero

;; ============================================================================
;; semlock_method_after_fork(rdi = args, rsi = nargs) -> rax = None
;; ============================================================================
DEF_FUNC_LOCAL semlock_method_after_fork, 16
    NO_KEYWORDS_RET "_after_fork() takes no keyword arguments", .fail
    cmp rsi, 1
    jne .arity
    mov rdi, [rdi]
    call mp_check_self
    ERR_NULL .fail
    mov qword [rax + PySemLockObject.sl_count], 0
    mov qword [rax + PySemLockObject.sl_last_tid], 0
    LOAD_NONE rax
    leave
    ret
.arity:
    FAIL exc_TypeError_type, "_after_fork() takes no arguments", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC semlock_method_after_fork

;; ============================================================================
;; Readonly getset getters: handle, kind, maxvalue, name
;; ============================================================================
;; semlock_get_handle(rdi = PySemLockObject*) -> rax = int Value
DEF_FUNC_LOCAL semlock_get_handle, 16
    mov rdi, [rdi + PySemLockObject.sl_handle]
    call val_from_i64
    leave
    ret
END_FUNC semlock_get_handle

;; semlock_get_kind(rdi = PySemLockObject*) -> rax = int Value
DEF_FUNC_LOCAL semlock_get_kind, 16
    mov rdi, [rdi + PySemLockObject.sl_kind]
    call val_from_i64
    leave
    ret
END_FUNC semlock_get_kind

;; semlock_get_maxvalue(rdi = PySemLockObject*) -> rax = int Value
DEF_FUNC_LOCAL semlock_get_maxvalue, 16
    mov rdi, [rdi + PySemLockObject.sl_maxvalue]
    call val_from_i64
    leave
    ret
END_FUNC semlock_get_maxvalue

;; semlock_get_name(rdi = PySemLockObject*) -> rax = str or None
DEF_FUNC_LOCAL semlock_get_name, 16
    mov rax, [rdi + PySemLockObject.sl_name]
    test rax, rax
    jz .none
    INCREF rax
    leave
    ret
.none:
    LOAD_NONE rax
    leave
    ret
END_FUNC semlock_get_name

;; ============================================================================
;; mp_sem_unlink(rdi = args, rsi = nargs) -> rax = None, or 0 on error
;; _multiprocessing.sem_unlink(name, /)
;; ============================================================================
DEF_FUNC_LOCAL mp_sem_unlink, 16
    NO_KEYWORDS_RET "sem_unlink() takes no keyword arguments", .fail
    cmp rsi, 1
    jne .arity
    mov rdi, [rdi]
    call mp_str_arg
    ERR_NULL .fail
    lea rdi, [rax + PyStrObject.data]
    call sem_unlink wrt ..plt
    test eax, eax
    js .oserr
    LOAD_NONE rax
    leave
    ret
.oserr:
    call __errno_location wrt ..plt
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    jmp .fail
.arity:
    FAIL exc_TypeError_type, "sem_unlink() takes exactly 1 argument", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC mp_sem_unlink

;; ============================================================================
;; Helper macros for populating semlock_type.tp_dict (held in rbx)
;; ============================================================================
MPM_KEY   equ 8
MPM_VAL   equ 16
MPM_DICT  equ 24
MPM_FLAGS equ 32
MPM_FRAME equ 32                        ; + 2 pushes = 48, 16-aligned

%macro SL_ADD_METHOD_KW 2
    CSTRING rdi, %2
    call str_from_cstr_heap
    mov [rbp - MPM_KEY], rax
    lea rdi, [rel %1]
    CSTRING rsi, %2
    extern builtin_func_new_kw
    call builtin_func_new_kw
    mov [rbp - MPM_VAL], rax
    mov rdi, rbx
    mov rsi, [rbp - MPM_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - MPM_VAL]
    call obj_decref
    mov rdi, [rbp - MPM_KEY]
    call obj_decref
%endmacro

%macro SL_ADD_METHOD 2
    CSTRING rdi, %2
    call str_from_cstr_heap
    mov [rbp - MPM_KEY], rax
    lea rdi, [rel %1]
    CSTRING rsi, %2
    call builtin_func_new
    mov [rbp - MPM_VAL], rax
    mov rdi, rbx
    mov rsi, [rbp - MPM_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - MPM_KEY]
    call obj_decref
    mov rdi, [rbp - MPM_VAL]
    call obj_decref
%endmacro

%macro SL_ADD_GETSET 2
    CSTRING rdi, %2
    call str_from_cstr_heap
    mov [rbp - MPM_KEY], rax
    lea rdi, [rel %1]
    xor esi, esi
    mov rdx, rax
    call getset_descr_new
    mov [rbp - MPM_VAL], rax
    lea rcx, [rel semlock_type]
    mov [rax + PyGetSetDescrObject.gs_owner], rcx
    mov rdi, rbx
    mov rsi, [rbp - MPM_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - MPM_KEY]
    call obj_decref
    mov rdi, [rbp - MPM_VAL]
    call obj_decref
%endmacro

;; ============================================================================
;; multiprocessing_module_create() -> rax = PyModuleObject*, or 0 on error
;; ============================================================================
global multiprocessing_module_create
DEF_FUNC multiprocessing_module_create, MPM_FRAME
    push rbx
    push r12

    ; 1. Build semlock_type.tp_dict
    call dict_new
    test rax, rax
    jz .fail
    mov rbx, rax

    SL_ADD_METHOD_KW semlock_method_acquire, "acquire"
    SL_ADD_METHOD semlock_method_release,    "release"
    SL_ADD_METHOD semlock_method_enter,      "__enter__"
    SL_ADD_METHOD semlock_method_exit,       "__exit__"
    SL_ADD_METHOD semlock_method_count,      "_count"
    SL_ADD_METHOD semlock_method_is_mine,    "_is_mine"
    SL_ADD_METHOD semlock_method_get_value,  "_get_value"
    SL_ADD_METHOD semlock_method_is_zero,    "_is_zero"
    SL_ADD_METHOD semlock_method_after_fork, "_after_fork"

    SL_ADD_GETSET semlock_get_handle,   "handle"
    SL_ADD_GETSET semlock_get_kind,     "kind"
    SL_ADD_GETSET semlock_get_maxvalue, "maxvalue"
    SL_ADD_GETSET semlock_get_name,     "name"

    ; __new__ staticmethod
    mov rdi, rbx
    lea rsi, [rel semlock_method_new]
    call add_new_staticmethod

    ; _rebuild classmethod
    lea rdi, [rel semlock_method_rebuild]
    lea rsi, [rel mp_n_rebuild]
    call builtin_func_new
    mov [rbp - MPM_VAL], rax
    mov edi, PyClassMethodObject_size
    lea rsi, [rel classmethod_descriptor_type]
    call gc_alloc
    mov rcx, [rbp - MPM_VAL]
    mov [rax + PyClassMethodObject.cm_callable], rcx
    mov qword [rax + PyClassMethodObject.cm_dict], 0
    mov [rbp - MPM_VAL], rax
    mov rdi, rax
    call gc_track
    lea rdi, [rel mp_n_rebuild]
    call str_from_cstr_heap
    mov [rbp - MPM_KEY], rax
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rbp - MPM_VAL]
    call dict_set_str
    mov rdi, [rbp - MPM_KEY]
    call obj_decref
    mov rdi, [rbp - MPM_VAL]
    call obj_decref

    ; SemLock.SEM_VALUE_MAX = 2147483647
    CSTRING rdi, "SEM_VALUE_MAX"
    call str_from_cstr_heap
    mov [rbp - MPM_KEY], rax
    mov rdi, SEM_VALUE_MAX
    call val_from_i64
    mov [rbp - MPM_VAL], rax
    mov rdi, rbx
    mov rsi, [rbp - MPM_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - MPM_KEY]
    call obj_decref
    mov rax, [rbp - MPM_VAL]
    DECREF_V rax, rcx

    lea rax, [rel semlock_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ; 2. Build _multiprocessing module dict
    call dict_new
    test rax, rax
    jz .fail
    mov r12, rax
    mov [rbp - MPM_DICT], rax

    ; SemLock type
    lea rdi, [rel mp_n_semlock]
    call str_from_cstr_heap
    mov [rbp - MPM_KEY], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel semlock_type]
    call dict_set_str
    mov rdi, [rbp - MPM_KEY]
    call obj_decref

    ; sem_unlink function (with __module__ = "_multiprocessing")
    lea rdi, [rel mp_n_sem_unlink]
    call str_from_cstr_heap
    mov [rbp - MPM_KEY], rax
    lea rdi, [rel mp_sem_unlink]
    lea rsi, [rel mp_n_sem_unlink]
    call builtin_func_new
    mov [rbp - MPM_VAL], rax
    lea rdi, [rel mp_n_module]
    call str_from_cstr_heap
    mov rcx, [rbp - MPM_VAL]
    mov [rcx + PyBuiltinObject.func_module], rax
    mov rdi, r12
    mov rsi, [rbp - MPM_KEY]
    mov rdx, rcx
    call dict_set_str
    mov rdi, [rbp - MPM_KEY]
    call obj_decref
    mov rdi, [rbp - MPM_VAL]
    call obj_decref

    ; flags = {'HAVE_SEM_OPEN': 1, 'HAVE_SEM_TIMEDWAIT': 1}
    call dict_new
    test rax, rax
    jz .fail
    mov [rbp - MPM_FLAGS], rax

    CSTRING rdi, "HAVE_SEM_OPEN"
    call str_from_cstr_heap
    mov [rbp - MPM_KEY], rax
    mov edi, 1
    call val_from_i64
    mov [rbp - MPM_VAL], rax
    mov rdi, [rbp - MPM_FLAGS]
    mov rsi, [rbp - MPM_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - MPM_KEY]
    call obj_decref
    mov rax, [rbp - MPM_VAL]
    DECREF_V rax, rcx

    CSTRING rdi, "HAVE_SEM_TIMEDWAIT"
    call str_from_cstr_heap
    mov [rbp - MPM_KEY], rax
    mov edi, 1
    call val_from_i64
    mov [rbp - MPM_VAL], rax
    mov rdi, [rbp - MPM_FLAGS]
    mov rsi, [rbp - MPM_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - MPM_KEY]
    call obj_decref
    mov rax, [rbp - MPM_VAL]
    DECREF_V rax, rcx

    CSTRING rdi, "flags"
    call str_from_cstr_heap
    mov [rbp - MPM_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - MPM_FLAGS]
    call dict_set_str
    mov rdi, [rbp - MPM_KEY]
    call obj_decref
    mov rdi, [rbp - MPM_FLAGS]
    call obj_decref

    ; 3. Wrap dict in PyModuleObject
    lea rdi, [rel mp_n_module]
    call str_from_cstr_heap
    mov [rbp - MPM_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - MPM_KEY]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC multiprocessing_module_create

section .data
align 8
global semlock_type
semlock_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq mp_semlock_tp_name               ; tp_name
    dq PySemLockObject_size             ; tp_basicsize
    dq semlock_dealloc                  ; tp_dealloc
    dq 0                                ; tp_repr (default object.__repr__)
    dq 0                                ; tp_str
    dq 0                                ; tp_hash (default identity hash)
    dq 0                                ; tp_call
    dq 0                                ; tp_getattr
    dq 0                                ; tp_setattr
    dq 0                                ; tp_richcompare
    dq 0                                ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init
    dq semlock_type_new                 ; tp_new
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict (set by multiprocessing_module_create)
    dq 0                                ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC ; tp_flags
    dq 0                                ; tp_bases
    dq semlock_traverse                 ; tp_traverse
    dq semlock_clear                    ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .rodata
align 8
mp_1e9:         dq 1000000000.0
mp_half:        dq 0.5
mp_max_timeout: dq 1000000000.0         ; >= 1e9 seconds -> wait without deadline

mp_n_module:       db "_multiprocessing", 0
mp_semlock_tp_name: db "_multiprocessing.SemLock", 0
mp_n_semlock:      db "SemLock", 0
mp_n_sem_unlink:   db "sem_unlink", 0
mp_n_rebuild:      db "_rebuild", 0
mp_n_acquire:      db "acquire", 0

mp_kw_kind:        db "kind", 0
mp_kw_value:       db "value", 0
mp_kw_maxvalue:    db "maxvalue", 0
mp_kw_name:        db "name", 0
mp_kw_unlink:      db "unlink", 0
mp_kw_block:       db "block", 0
mp_kw_timeout:     db "timeout", 0

align 8
mp_new_kwnames:
    dq mp_kw_kind, mp_kw_value, mp_kw_maxvalue, mp_kw_name, mp_kw_unlink, 0

mp_acq_kwnames:
    dq mp_kw_block, mp_kw_timeout, 0
