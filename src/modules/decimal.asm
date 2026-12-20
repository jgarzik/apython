; decimal.asm - native `_decimal`, over the vendored libmpdec: the objects,
; the current context, trapped conditions, and conversion to and from Decimal.
;
; The arithmetic is libmpdec's (vendor/libmpdec).  Every function of it called
; here is one of the "quiet" ones: it reports through a status word, and
; dec_finish turns the trapped part of that into an exception.
;
; See also decimal_num.asm (Decimal's methods) and decimal_ctx.asm (Context,
; SignalDict, the module).

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "decimal.inc"

extern __gmpz_set_str
extern ap_free
extern ap_malloc
extern builtin_sub_alloc
extern contextvar_current
extern contextvar_store
extern decimal_type
extern dec_context_type
extern exc_format
extern exc_install
extern exc_MemoryError_type
extern exc_new
extern exc_OverflowError_type
extern exc_RuntimeError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern float_int
extern float_to_f64
extern float_type
extern gc_visit_subclass
extern int_base_str
extern int_fits_i64
extern int_is_integer
extern int_mul
extern int_new_gmp
extern int_power
extern int_shrink
extern int_to_i64
extern list_append
extern list_new
extern list_type
extern mpd_free
extern mpd_qcopy
extern mpd_qfinalize
extern mpd_qmul
extern mpd_qnew
extern mpd_qpow
extern mpd_qround_to_int
extern mpd_qset_ssize
extern mpd_qset_string
extern mpd_qset_uint
extern mpd_del
extern mpd_setdigits
extern mpd_seterror
extern mpd_setspecial
extern mpd_to_sci
extern mpd_to_sci_size
extern obj_as_c_long
extern obj_decref
extern str_decimal_ascii
extern str_new
extern str_type
extern strlen
extern tuple_from_iterable
extern tuple_type
extern type_is_subtype
extern val_from_i64

section .text

;; ############################################################################
;;                       THE OBJECTS
;; ############################################################################

;; dec_init_fields(rdi = an object to be a Decimal) -> rax = it, as 0 digits
;; ABI: leaf
DEF_FUNC_BARE_LOCAL dec_init_fields
    mov qword [rdi + PyDecimal.hash], -1
    xor eax, eax
    mov qword [rdi + PyDecimal.mpd + Mpd.flags], MPD_STATIC | MPD_STATIC_DATA
    mov [rdi + PyDecimal.mpd + Mpd.exp], rax
    mov [rdi + PyDecimal.mpd + Mpd.digits], rax
    mov [rdi + PyDecimal.mpd + Mpd.len], rax
    mov qword [rdi + PyDecimal.mpd + Mpd.alloc], DEC_INLINE_WORDS
    lea rax, [rdi + PyDecimal.words]
    mov [rdi + PyDecimal.mpd + Mpd.data], rax
    mov rax, rdi
    ret
END_FUNC dec_init_fields

;; dec_alloc() -> rax = a new Decimal for libmpdec to write
DEF_FUNC dec_alloc
    mov edi, PyDecimal_size
    call ap_malloc
    INIT_OBJ_RC rax
    lea rcx, [rel decimal_type]
    mov [rax + PyObject.ob_type], rcx
    mov rdi, rax
    leave
    jmp dec_init_fields
END_FUNC dec_alloc

;; dec_alloc_type(rdi = Decimal or a subclass) -> rax = a new one of that type
DEF_FUNC_LOCAL dec_alloc_type
    CMP_SYM rdi, decimal_type
    je .plain
    call builtin_sub_alloc
    mov rdi, rax
    leave
    jmp dec_init_fields
.plain:
    leave
    jmp dec_alloc
END_FUNC dec_alloc_type

;; dec_dealloc(rdi = a Decimal) -> nothing
DEF_FUNC dec_dealloc, 8         ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    test byte [rdi + PyDecimal.mpd + Mpd.flags], MPD_DATAFLAGS
    jnz .free
    mov rdi, [rdi + PyDecimal.mpd + Mpd.data]
    call [rel mpd_free]
.free:
    mov rdi, rbx
    call ap_free
    pop rbx
    leave
    ret
END_FUNC dec_dealloc

;; dec_clear(rdi = a Decimal) -> eax = 0; what it held is freed, and it is 0
;; A subclass instance's alone: its instance_dealloc does the rest.
DEF_FUNC dec_clear, 8           ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    test byte [rdi + PyDecimal.mpd + Mpd.flags], MPD_DATAFLAGS
    jnz .inline
    mov rdi, [rdi + PyDecimal.mpd + Mpd.data]
    call [rel mpd_free]
.inline:
    mov rdi, rbx
    call dec_init_fields
    mov qword [rbx + PyDecimal.words], 0
    mov qword [rbx + PyDecimal.mpd + Mpd.len], 1
    mov qword [rbx + PyDecimal.mpd + Mpd.digits], 1
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC dec_clear

;; dec_traverse(rdi = an instance of a subclass, r14 = visit) -> eax = 0
DEF_FUNC dec_traverse
    mov esi, PyDecimal_size
    call gc_visit_subclass
    xor eax, eax
    leave
    ret
END_FUNC dec_traverse

;; dec_is_subtype(rdi = an object) -> eax = 1 when its type is below Decimal
DEF_FUNC dec_is_subtype
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel decimal_type]
    call type_is_subtype
    leave
    ret
END_FUNC dec_is_subtype

;; dec_set_triple(rdi = a new Decimal, rsi = a coefficient of one word,
;;                rdx = the exponent) -> rax = the Decimal
DEF_FUNC dec_set_triple, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov [rdi + PyDecimal.words], rsi
    mov qword [rdi + PyDecimal.mpd + Mpd.len], 1
    mov [rdi + PyDecimal.mpd + Mpd.exp], rdx
    lea rdi, [rdi + PyDecimal.mpd]
    call mpd_setdigits
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC dec_set_triple

;; ############################################################################
;;                       CONTEXTS
;; ############################################################################

;; ctx_is(rdi = a Value) -> eax = 1 when it is a Context
DEF_FUNC ctx_is
    V_TEST_PTR rdi, rax
    ja .no
    IS_OBJ_TYPE rdi, dec_context_type
    je .yes
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel dec_context_type]
    call type_is_subtype
    leave
    ret
.yes:
    mov eax, 1
    leave
    ret
.no:
    xor eax, eax
    leave
    ret
END_FUNC ctx_is

;; ctx_alloc(rdi = Context or a subclass) -> rax = a new one, with the default
;;   settings
DEF_FUNC ctx_alloc
    CMP_SYM rdi, dec_context_type
    je .plain
    call builtin_sub_alloc
    jmp .fill
.plain:
    mov edi, PyDecContext_size
    call ap_malloc
    INIT_OBJ_RC rax
    lea rcx, [rel dec_context_type]
    mov [rax + PyObject.ob_type], rcx
.fill:
    lea rsi, [rel dec_default_settings]
    mov rcx, [rel dec_default_context]
    test rcx, rcx
    jz .copy
    lea rsi, [rcx + PyDecContext.ctx]
.copy:
    COPY_SETTINGS rax + PyDecContext.ctx, rsi
    mov qword [rax + PyDecContext.capitals], 1
    mov qword [rax + PyDecContext.traps], 0
    mov qword [rax + PyDecContext.flags], 0
    leave
    ret
END_FUNC ctx_alloc

;; ctx_clear(rdi = a Context) -> eax = 0
;; A SignalDict that outlives its context shows nothing from then on.
DEF_FUNC ctx_clear, 8           ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    xor eax, eax
    xchg rax, [rbx + PyDecContext.traps]
    test rax, rax
    jz .flags
    mov qword [rax + PySignalDict.word], 0
    mov rdi, rax
    call obj_decref
.flags:
    xor eax, eax
    xchg rax, [rbx + PyDecContext.flags]
    test rax, rax
    jz .done
    mov qword [rax + PySignalDict.word], 0
    mov rdi, rax
    call obj_decref
.done:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ctx_clear

;; ctx_dealloc(rdi = a Context) -> nothing
DEF_FUNC ctx_dealloc, 8         ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call ctx_clear
    mov rdi, rbx
    call ap_free
    pop rbx
    leave
    ret
END_FUNC ctx_dealloc

;; ctx_traverse(rdi = an instance of a subclass, r14 = visit) -> eax = 0
DEF_FUNC ctx_traverse, 8        ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyDecContext.traps]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyDecContext.flags]
    VISIT_V rdi, rax
    mov rdi, rbx
    mov esi, PyDecContext_size
    call gc_visit_subclass
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ctx_traverse

;; ctx_copy_of(rdi = a Context) -> rax = a plain Context with its settings
DEF_FUNC ctx_copy_of, 8         ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    lea rdi, [rel dec_context_type]
    call ctx_alloc
    COPY_SETTINGS rax + PyDecContext.ctx, rbx + PyDecContext.ctx
    mov dword [rax + PyDecContext.ctx + MpdCtx.newtrap], 0
    mov rcx, [rbx + PyDecContext.capitals]
    mov [rax + PyDecContext.capitals], rcx
    pop rbx
    leave
    ret
END_FUNC ctx_copy_of

;; dec_context() -> rax = this thread's current context, borrowed
;;
;; It is the value of a ContextVar.  The last answer is kept, and stands for as
;; long as nothing has been stored in the thread's contextvars.Context and no
;; other one has been entered, which ts_context_ver counts.
DEF_FUNC_BARE dec_context
    mov rax, [gs:ThreadState.ts_dec_context]
    mov rcx, [gs:ThreadState.ts_context_ver]
    cmp rcx, [gs:ThreadState.ts_dec_context_ver]
    jne dec_context_lookup
    test rax, rax
    jz dec_context_lookup
    ret
END_FUNC dec_context

;; dec_context_lookup() -> rax = what the ContextVar says, or a new context
DEF_FUNC_LOCAL dec_context_lookup, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rdi, [rel dec_context_var]
    call contextvar_current
    test rax, rax
    jz .make
    mov rbx, rax
    mov rdi, rax
    call ctx_is                 ; the variable can be reached and set by others
    test eax, eax
    jnz .have
    mov rdi, rbx
    DECREF_V rdi, rax
.make:
    mov rdi, [rel dec_default_context]
    call ctx_copy_of
    mov dword [rax + PyDecContext.ctx + MpdCtx.status], 0
    mov rbx, rax
    mov rdi, [rel dec_context_var]
    mov rsi, rax
    call contextvar_store
.have:
    mov rdi, rbx
    call obj_decref             ; the contextvars.Context holds it
    mov [gs:ThreadState.ts_dec_context], rbx
    mov rax, [gs:ThreadState.ts_context_ver]
    mov [gs:ThreadState.ts_dec_context_ver], rax
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC dec_context_lookup

;; ctx_optional(rdi = a Value or 0) -> rax = that context, or the current one for
;;   None and 0; borrowed
;; Fails: 0
DEF_FUNC ctx_optional, 8        ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    test rdi, rdi
    jz .current
    IS_NONE rdi
    je .current
    call ctx_is
    test eax, eax
    jz .bad
    mov rax, rbx
    pop rbx
    leave
    ret
.current:
    call dec_context
    pop rbx
    leave
    ret
.bad:
    SET_EXC exc_TypeError_type, "optional argument must be a context"
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC ctx_optional

;; ############################################################################
;;                       CONDITIONS
;; ############################################################################

;; dec_raise(esi = the conditions that are trapped) -> nothing; sets the
;;   exception: the first signal's, with a list of every condition
DR_BITS  equ 8
DR_FRAME equ 16                 ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL dec_raise, DR_FRAME
    push rbx
    push r12
    mov [rbp - DR_BITS], rsi
    test esi, DC_MALLOC
    jnz .memory
    xor edi, edi
    call list_new
    mov r12, rax
    xor ebx, ebx
.condition:
    lea rcx, [rel dec_condition_bits]
    mov ecx, [rcx + rbx*4]
    test [rbp - DR_BITS], ecx
    jz .next
    lea rcx, [rel dec_condition_types]
    mov rdi, r12
    mov rsi, [rcx + rbx*8]
    call list_append            ; err: a list that can only grow
.next:
    inc ebx
    cmp ebx, CONDITION_COUNT + SIGNAL_COUNT - 1
    jb .condition
    xor ebx, ebx
.signal:
    lea rcx, [rel dec_signal_bits]
    mov ecx, [rcx + rbx*4]
    test [rbp - DR_BITS], ecx
    jnz .found
    inc ebx
    cmp ebx, SIGNAL_COUNT
    jb .signal
    SET_EXC exc_RuntimeError_type, "internal error in flags_as_exception"
    jmp .drop
.found:
    lea rcx, [rel dec_signal_types]
    mov rdi, [rcx + rbx*8]
    mov rsi, r12
    call exc_new
    mov rdi, rax
    call exc_install
.drop:
    mov rdi, r12
    call obj_decref
.out:
    pop r12
    pop rbx
    leave
    ret
.memory:
    call dec_no_memory
    jmp .out
END_FUNC dec_raise

;; dec_no_memory() -> rax = 0, with MemoryError set
DEF_FUNC dec_no_memory
    lea rdi, [rel exc_MemoryError_type]
    xor esi, esi
    call exc_new
    mov rdi, rax
    call exc_install
    xor eax, eax
    leave
    ret
END_FUNC dec_no_memory

;; dec_signal(rdi = a Context, esi = conditions) -> eax = 1 when one of them is
;;   trapped, with the exception set
DEF_FUNC dec_signal
    or [rdi + PyDecContext.ctx + MpdCtx.status], esi
    mov eax, [rdi + PyDecContext.ctx + MpdCtx.traps]
    or eax, DC_MALLOC
    and esi, eax
    jz .quiet
    call dec_raise
    mov eax, 1
    leave
    ret
.quiet:
    xor eax, eax
    leave
    ret
END_FUNC dec_signal

;; dec_finish(rdi = a result, rsi = the Context, edx = its status word)
;;   -> rax = the result
;; Fails: 0, and the result is released
DEF_FUNC_BARE dec_finish
    mov rax, rdi
    test edx, edx
    jnz dec_finish_status
    ret
END_FUNC dec_finish

;; dec_finish_status(as dec_finish) -> rax = the result
;; Fails: 0
DEF_FUNC_LOCAL dec_finish_status, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, rsi
    mov esi, edx
    call dec_signal
    test eax, eax
    jnz .raised
    mov rax, rbx
    pop rbx
    leave
    ret
.raised:
    mov rdi, rbx
    call obj_decref
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC dec_finish_status

;; dec_finish_exact(as dec_finish) -> rax = the result
;; Fails: 0
;; For a conversion that has to be exact: one that is not is InvalidOperation,
;; and nothing short of an error is recorded.
DFE_CTX    equ 8
DFE_STATUS equ 16
DFE_FRAME  equ 24               ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL dec_finish_exact, DFE_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - DFE_CTX], rsi
    mov [rbp - DFE_STATUS], rdx
    test edx, DC_INEXACT | DC_ROUNDED | DC_CLAMPED
    jz .exact
    lea rdi, [rdi + PyDecimal.mpd]
    mov esi, DC_INV_OP
    lea rdx, [rbp - DFE_STATUS]
    call mpd_seterror
.exact:
    mov rdi, rbx
    mov rsi, [rbp - DFE_CTX]
    mov edx, [rbp - DFE_STATUS]
    and edx, DC_ERRORS
    call dec_finish             ; err: 0 is the answer then
    pop rbx
    leave
    ret
END_FUNC dec_finish_exact

;; ############################################################################
;;                       TO DECIMAL
;; ############################################################################
;; An "exact" conversion is the constructor's; the other one is
;; Context.create_decimal()'s, and rounds to the context.

;; dec_from_cstr(rdi = the type, rsi = a C string, rdx = the Context, ecx = 1 to
;;   be exact) -> rax = a new Decimal
;; Fails: 0
DFC_CTX    equ 8
DFC_EXACT  equ 16
DFC_STR    equ 24
DFC_STATUS equ 32
DFC_FRAME  equ 40               ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL dec_from_cstr, DFC_FRAME
    push rbx
    mov [rbp - DFC_CTX], rdx
    mov [rbp - DFC_EXACT], rcx
    mov [rbp - DFC_STR], rsi
    mov qword [rbp - DFC_STATUS], 0
    call dec_alloc_type
    mov rbx, rax
    lea rdi, [rax + PyDecimal.mpd]
    mov rsi, [rbp - DFC_STR]
    mov rdx, [rbp - DFC_CTX]
    add rdx, PyDecContext.ctx
    cmp dword [rbp - DFC_EXACT], 0
    je .set
    lea rdx, [rel dec_max_settings]
.set:
    lea rcx, [rbp - DFC_STATUS]
    call mpd_qset_string
    mov rdi, rbx
    mov rsi, [rbp - DFC_CTX]
    mov edx, [rbp - DFC_STATUS]
    cmp dword [rbp - DFC_EXACT], 0
    pop rbx
    leave
    je dec_finish
    jmp dec_finish_exact
END_FUNC dec_from_cstr

;; dec_from_str(rdi = the type, rsi = a str, rdx = the Context, ecx = 1 to be
;;   exact, and to take spaces around it and underscores in it)
;;   -> rax = a new Decimal
;; Fails: 0
DFS_TYPE  equ 8
DFS_CTX   equ 16
DFS_EXACT equ 24
DFS_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL dec_from_str, DFS_FRAME
    push rbx
    push r12
    mov [rbp - DFS_TYPE], rdi
    mov [rbp - DFS_CTX], rdx
    mov [rbp - DFS_EXACT], rcx
    mov rbx, rsi
    mov rdi, rsi
    call str_decimal_ascii      ; what it cannot change libmpdec refuses
    test rax, rax
    jz .ascii
.copied:
    mov r12, rax
    mov rbx, rax                ; where the number starts
    mov rdi, rax
    mov rsi, rdx
    cmp dword [rbp - DFS_EXACT], 0
    je .whole
    call dec_tidy
    mov rbx, rax
    mov rsi, rdx
.whole:
    mov [rbx + rsi], byte 0
    ; A NUL in the middle would end the C string early: refuse it.
    push rsi
    push rsi
    mov rdi, rbx
    call strlen wrt ..plt
    pop rsi
    pop rsi
    cmp rax, rsi
    je .convert
    mov byte [rbx], 0
.convert:
    mov rdi, [rbp - DFS_TYPE]
    mov rsi, rbx
    mov rdx, [rbp - DFS_CTX]
    mov rcx, [rbp - DFS_EXACT]
    call dec_from_cstr          ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, r12
    call ap_free
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.ascii:
    ; Nothing to change, and most often nothing to strip: then it is read in
    ; place.
    mov rdx, [rbx + PyStrObject.ob_size]
    lea rsi, [rbx + PyStrObject.data]
    xor ecx, ecx
.scan:
    cmp rcx, rdx
    jae .in_place
    movzx eax, byte [rsi + rcx]
    inc rcx
    cmp eax, ' '
    jbe .copy
    cmp eax, '_'
    jne .scan
.copy:
    lea rdi, [rdx + 1]
    call ap_malloc
    mov rdx, [rbx + PyStrObject.ob_size]
    lea rsi, [rbx + PyStrObject.data]
    mov rdi, rax
    mov rcx, rdx
    rep movsb
    jmp .copied
.in_place:
    mov rdi, [rbp - DFS_TYPE]
    mov rdx, [rbp - DFS_CTX]
    mov rcx, [rbp - DFS_EXACT]
    pop r12
    pop rbx
    leave
    jmp dec_from_cstr
END_FUNC dec_from_str

;; dec_tidy(rdi = text, rsi = its length) -> rax = where it starts without the
;;   spaces around it, rdx = its length without underscores, which are removed
;; ABI: leaf
DEF_FUNC_BARE_LOCAL dec_tidy
.right:
    test rsi, rsi
    jz .empty
    movzx eax, byte [rdi + rsi - 1]
    cmp eax, ' '
    je .drop_right
    lea ecx, [rax - 9]
    cmp ecx, 4
    jbe .drop_right
    lea ecx, [rax - 0x1C]
    cmp ecx, 3
    ja .left
.drop_right:
    dec rsi
    jmp .right
.left:
    movzx eax, byte [rdi]
    cmp eax, ' '
    je .drop_left
    lea ecx, [rax - 9]
    cmp ecx, 4
    jbe .drop_left
    lea ecx, [rax - 0x1C]
    cmp ecx, 3
    ja .underscores
.drop_left:
    inc rdi
    dec rsi
    jmp .left                   ; there is something else: the right end stopped
.underscores:
    xor ecx, ecx
    xor edx, edx
.next:
    movzx eax, byte [rdi + rcx]
    inc rcx
    cmp eax, '_'
    je .skip
    mov [rdi + rdx], al
    inc rdx
.skip:
    cmp rcx, rsi
    jb .next
    mov rax, rdi
    ret
.empty:
    xor edx, edx
    mov rax, rdi
    ret
END_FUNC dec_tidy

;; dec_from_int(rdi = the type, rsi = an int Value, rdx = the Context, ecx = 1
;;   to be exact) -> rax = a new Decimal
;; Fails: 0
DFI_CTX    equ 8
DFI_EXACT  equ 16
DFI_INT    equ 24
DFI_STATUS equ 32
DFI_FRAME  equ 40               ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL dec_from_int, DFI_FRAME
    push rbx
    mov [rbp - DFI_CTX], rdx
    mov [rbp - DFI_EXACT], rcx
    mov [rbp - DFI_INT], rsi
    mov qword [rbp - DFI_STATUS], 0
    mov rbx, rdi
    V_IS_INT rsi, rax
    jae .word
    mov rdi, rsi
    call int_fits_i64
    test eax, eax
    jz .long
.word:
    mov rdi, rbx
    call dec_alloc_type
    mov rbx, rax
    mov rdi, [rbp - DFI_INT]
    call int_to_i64
    mov rsi, rax
    lea rdi, [rbx + PyDecimal.mpd]
    mov rdx, [rbp - DFI_CTX]
    add rdx, PyDecContext.ctx
    cmp dword [rbp - DFI_EXACT], 0
    je .set
    lea rdx, [rel dec_max_settings]
.set:
    lea rcx, [rbp - DFI_STATUS]
    call mpd_qset_ssize
    mov rdi, rbx
    mov rsi, [rbp - DFI_CTX]
    mov edx, [rbp - DFI_STATUS]
    cmp dword [rbp - DFI_EXACT], 0
    pop rbx
    leave
    je dec_finish
    jmp dec_finish_exact
.long:
    ; Through its digits: GMP's conversion is the one that is not quadratic.
    mov rdi, [rbp - DFI_INT]
    mov esi, 10
    xor edx, edx
    call int_base_str
    mov [rbp - DFI_INT], rax
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rbp - DFI_CTX]
    mov rcx, [rbp - DFI_EXACT]
    call dec_from_cstr          ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, [rbp - DFI_INT]
    call ap_free
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC dec_from_int

;; dec_is_float(rdi = a Value) -> eax = 1 when it is a float
;; ABI: leaf
DEF_FUNC_BARE dec_is_float
    V_IS_FLOAT rdi, rax
    jb .yes
    V_TEST_PTR rdi, rax
    ja .no
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, float_type
    je .yes
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_FLOAT_SUBCLASS
    jnz .yes
.no:
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret
END_FUNC dec_is_float

;; dec_from_float_exact(rdi = the type, rsi = a float or int Value, rdx = the
;;   Context) -> rax = a new Decimal, exactly that
;; Fails: 0
;;
;; m * 2**-k is m * 5**k * 10**-k, so the coefficient is a product.
DFF_TYPE   equ 8
DFF_CTX    equ 16
DFF_BITS   equ 24
DFF_K      equ 32
DFF_M      equ 40
DFF_STATUS equ 48
DFF_TMP    equ 56
DFF_FRAME  equ 64               ; + 2 pushes = 80, 16-aligned
DEF_FUNC dec_from_float_exact, DFF_FRAME
    push rbx
    push r12
    mov [rbp - DFF_TYPE], rdi
    mov [rbp - DFF_CTX], rdx
    mov rbx, rsi
    mov qword [rbp - DFF_STATUS], 0
    mov rdi, rsi
    call int_is_integer
    test eax, eax
    jnz .int
    mov rdi, rbx
    call dec_is_float
    test eax, eax
    jz .bad
    mov rdi, rbx
    call float_to_f64
    movq rax, xmm0
    mov [rbp - DFF_BITS], rax
    mov rcx, rax
    shr rcx, 52
    and ecx, 0x7FF
    cmp ecx, 0x7FF
    je .special
    mov rdx, 0x000FFFFFFFFFFFFF
    and rdx, rax                ; the mantissa
    test ecx, ecx
    jz .subnormal
    bts rdx, 52
    jmp .scaled
.subnormal:
    mov ecx, 1
.scaled:
    sub ecx, 1075               ; the value is rdx * 2**ecx
    test rdx, rdx
    jz .zero
    bsf rax, rdx
    test ecx, ecx
    jns .whole
    ; Cancel what twos there are.
    mov r8d, ecx
    neg r8d
    cmp eax, r8d
    cmova eax, r8d
    xchg eax, ecx
    shr rdx, cl
    add eax, ecx
    neg eax
    mov [rbp - DFF_K], rax
    mov [rbp - DFF_M], rdx
    jmp .fraction
.zero:
    mov qword [rbp - DFF_K], 0
    mov qword [rbp - DFF_M], 0
    jmp .fraction
.whole:
    ; An integer, past 2**52: int has the digits.
    mov rdi, rbx
    call float_int              ; err: it is finite
    mov r12, rax
    mov rdi, [rbp - DFF_TYPE]
    mov rsi, rax
    mov rdx, [rbp - DFF_CTX]
    mov ecx, 1
    call dec_from_int           ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, r12
    DECREF_V rdi, rax
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.fraction:
    mov rdi, [rbp - DFF_TYPE]
    call dec_alloc_type
    mov rbx, rax
    lea rdi, [rax + PyDecimal.mpd]
    mov rsi, [rbp - DFF_M]
    lea rdx, [rel dec_max_settings]
    lea rcx, [rbp - DFF_STATUS]
    call mpd_qset_uint
    cmp qword [rbp - DFF_K], 0
    je .signed
    call mpd_qnew
    test rax, rax
    jz .memory
    mov r12, rax
    mov rdi, rax
    mov esi, 5
    lea rdx, [rel dec_max_settings]
    lea rcx, [rbp - DFF_STATUS]
    call mpd_qset_uint
    call mpd_qnew
    test rax, rax
    jz .memory_power
    mov [rbp - DFF_TMP], rax
    mov rdi, rax
    mov rsi, [rbp - DFF_K]
    lea rdx, [rel dec_max_settings]
    lea rcx, [rbp - DFF_STATUS]
    call mpd_qset_uint
    mov rdi, r12
    mov rsi, r12
    mov rdx, [rbp - DFF_TMP]
    lea rcx, [rel dec_max_settings]
    lea r8, [rbp - DFF_STATUS]
    call mpd_qpow
    lea rdi, [rbx + PyDecimal.mpd]
    mov rsi, rdi
    mov rdx, r12
    lea rcx, [rel dec_max_settings]
    lea r8, [rbp - DFF_STATUS]
    call mpd_qmul
    mov rdi, [rbp - DFF_TMP]
    call mpd_del
    mov rdi, r12
    call mpd_del
.signed:
    mov rax, [rbp - DFF_BITS]
    shr rax, 63
    or [rbx + PyDecimal.mpd + Mpd.flags], al
    mov rax, [rbp - DFF_K]
    neg rax
    mov [rbx + PyDecimal.mpd + Mpd.exp], rax
    mov rdi, rbx
    mov rsi, [rbp - DFF_CTX]
    mov edx, [rbp - DFF_STATUS]
    pop r12
    pop rbx
    leave
    jmp dec_finish
.memory_power:
    mov rdi, r12
    call mpd_del
.memory:
    mov rdi, rbx
    call obj_decref
    call dec_no_memory
    pop r12
    pop rbx
    leave
    ret
.special:
    mov rdi, [rbp - DFF_TYPE]
    call dec_alloc_type
    mov rbx, rax
    lea rdi, [rax + PyDecimal.mpd]
    mov rax, [rbp - DFF_BITS]
    xor r8d, r8d
    mov rcx, rax
    shl rcx, 12                 ; a NaN's sign is not kept
    mov rsi, rax
    shr rsi, 63
    mov edx, MPD_INF
    mov eax, MPD_NAN
    test rcx, rcx
    cmovnz edx, eax
    cmovnz esi, r8d
    call mpd_setspecial
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.int:
    mov rdi, [rbp - DFF_TYPE]
    mov rsi, rbx
    mov rdx, [rbp - DFF_CTX]
    mov ecx, 1
    pop r12
    pop rbx
    leave
    jmp dec_from_int
.bad:
    SET_EXC exc_TypeError_type, "argument must be int or float"
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_from_float_exact

;; dec_round_to(rdi = a Decimal, owned, rsi = the Context) -> rax = it, rounded
;;   to the context in place
;; Fails: 0, and it is released
DRT_CTX    equ 8
DRT_STATUS equ 16
DRT_FRAME  equ 24               ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL dec_round_to, DRT_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - DRT_CTX], rsi
    mov qword [rbp - DRT_STATUS], 0
    add rdi, PyDecimal.mpd
    add rsi, PyDecContext.ctx
    lea rdx, [rbp - DRT_STATUS]
    call mpd_qfinalize
    mov rdi, rbx
    mov rsi, [rbp - DRT_CTX]
    mov edx, [rbp - DRT_STATUS]
    pop rbx
    leave
    jmp dec_finish
END_FUNC dec_round_to

;; dec_from_float(rdi = a float or int Value, rsi = the Context) -> rax = a new
;;   Decimal, rounded to the context
;; Fails: 0
DEF_FUNC dec_from_float, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rsi
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel decimal_type]
    call dec_from_float_exact
    ERR_NULL .out
    mov rdi, rax
    mov rsi, rbx
    call dec_round_to           ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
END_FUNC dec_from_float

;; dec_copy_as(rdi = the type, rsi = a Decimal, rdx = the Context) -> rax = a
;;   Decimal of that type with its value
;; Fails: 0
DCA_SRC    equ 8
DCA_CTX    equ 16
DCA_STATUS equ 24
DCA_FRAME  equ 24               ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL dec_copy_as, DCA_FRAME
    push rbx
    CMP_SYM rdi, decimal_type
    jne .copy
    IS_OBJ_TYPE rsi, decimal_type
    jne .copy
    INCREF rsi
    mov rax, rsi
    pop rbx
    leave
    ret
.copy:
    mov [rbp - DCA_SRC], rsi
    mov [rbp - DCA_CTX], rdx
    mov qword [rbp - DCA_STATUS], 0
    call dec_alloc_type
    mov rbx, rax
    lea rdi, [rax + PyDecimal.mpd]
    mov rsi, [rbp - DCA_SRC]
    add rsi, PyDecimal.mpd
    lea rdx, [rbp - DCA_STATUS]
    call mpd_qcopy
    mov rdi, rbx
    mov rsi, [rbp - DCA_CTX]
    mov edx, [rbp - DCA_STATUS]
    pop rbx
    leave
    jmp dec_finish
END_FUNC dec_copy_as

;; dec_apply(rdi = a Decimal, rsi = the Context) -> rax = a new Decimal: it,
;;   rounded to the context
;; Fails: 0
DAP_SRC    equ 8
DAP_CTX    equ 16
DAP_STATUS equ 24
DAP_FRAME  equ 24               ; + 1 push = 32, 16-aligned
DEF_FUNC dec_apply, DAP_FRAME
    push rbx
    mov [rbp - DAP_SRC], rdi
    mov [rbp - DAP_CTX], rsi
    mov qword [rbp - DAP_STATUS], 0
    call dec_alloc
    mov rbx, rax
    lea rdi, [rax + PyDecimal.mpd]
    mov rsi, [rbp - DAP_SRC]
    add rsi, PyDecimal.mpd
    lea rdx, [rbp - DAP_STATUS]
    call mpd_qcopy
    mov rdi, rbx
    mov rsi, [rbp - DAP_CTX]
    mov edx, [rbp - DAP_STATUS]
    call dec_finish
    ERR_NULL .out
    mov rdi, rax
    mov rsi, [rbp - DAP_CTX]
    call dec_round_to           ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
END_FUNC dec_apply

;; dec_is_seq(rdi = a Value) -> eax = 1 when it is a tuple or a list
;; ABI: leaf
DEF_FUNC_BARE_LOCAL dec_is_seq
    V_TEST_PTR rdi, rax
    ja .no
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_TUPLE_SUBCLASS | TYPE_FLAG_LIST_SUBCLASS
    jnz .yes
    IS_TYPE rax, tuple_type
    je .yes
    IS_TYPE rax, list_type
    je .yes
.no:
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret
END_FUNC dec_is_seq

;; dec_as_tuple(rdi = a Value) -> rax = a tuple of what that tuple or list
;;   holds, owned: a list can be resized while it is being read
;; Fails: 0?, and nothing is set when it is neither
DEF_FUNC_LOCAL dec_as_tuple, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call dec_is_seq
    test eax, eax
    jz .out
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, tuple_type
    je .tuple
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_TUPLE_SUBCLASS
    jnz .tuple
    mov rdi, rbx
    call tuple_from_iterable    ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.tuple:
    INCREF rbx
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC dec_as_tuple

;; dec_from_seq(rdi = the type, rsi = a (sign, digits, exponent) tuple or list,
;;   rdx = the Context, ecx = 1 to be exact) -> rax = a new Decimal
;; Fails: 0
DSQ_TYPE  equ 8
DSQ_CTX   equ 16
DSQ_EXACT equ 24
DSQ_SIGN  equ 32                ; '+' or '-'
DSQ_EXP   equ 40                ; the exponent, or the text of a special value
DSQ_KIND  equ 48                ; 0 a number, 1 a NaN, 2 an infinity
DSQ_COUNT equ 56
DSQ_OUTER equ 64                ; the two tuples, held
DSQ_INNER equ 72
DSQ_FRAME equ 80                ; + 4 pushes = 112, 16-aligned
DEF_FUNC_LOCAL dec_from_seq, DSQ_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov [rbp - DSQ_TYPE], rdi
    mov [rbp - DSQ_CTX], rdx
    mov [rbp - DSQ_EXACT], rcx
    xor r12d, r12d              ; the buffer
    mov [rbp - DSQ_INNER], r12
    mov [rbp - DSQ_OUTER], r12
    mov rdi, rsi
    call dec_as_tuple
    ERR_PENDING .fail
    test rax, rax
    jz .not_seq
    mov [rbp - DSQ_OUTER], rax
    cmp qword [rax + PyTupleObject.ob_size], 3
    jne .not_three
    mov rbx, [rax + PyTupleObject.ob_item]
    ; The sign
    mov rdi, [rbx]
    call int_is_integer
    test eax, eax
    jz .bad_sign
    mov rdi, [rbx]
    call obj_as_c_long          ; err: told by edx
    test edx, edx
    jnz .fail
    cmp rax, 1
    ja .bad_sign
    mov ecx, '+'
    mov edx, '-'
    test eax, eax
    cmovnz ecx, edx
    mov [rbp - DSQ_SIGN], rcx
    ; The exponent, or what kind of special value it is
    mov qword [rbp - DSQ_KIND], 0
    mov r13, [rbx + 16]
    V_TEST_PTR r13, rax
    ja .number
    mov rax, [r13 + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, .number
    cmp qword [r13 + PyStrObject.ob_size], 1
    jne .bad_special
    movzx eax, byte [r13 + PyStrObject.data]
    mov qword [rbp - DSQ_KIND], 1
    CSTRING rcx, "NaN"
    cmp eax, 'n'
    je .have_special
    CSTRING rcx, "sNaN"
    cmp eax, 'N'
    je .have_special
    mov qword [rbp - DSQ_KIND], 2
    CSTRING rcx, "Inf"
    cmp eax, 'F'
    jne .bad_special
.have_special:
    mov [rbp - DSQ_EXP], rcx
    jmp .digits
.number:
    mov rdi, r13
    call int_is_integer
    test eax, eax
    jz .bad_exponent
    mov rdi, r13
    call dec_ssize              ; err: told by edx
    test edx, edx
    jnz .fail
    mov [rbp - DSQ_EXP], rax
.digits:
    mov rdi, [rbx + 8]
    call dec_as_tuple
    ERR_PENDING .fail
    test rax, rax
    jz .bad_digits
    mov [rbp - DSQ_INNER], rax
    mov r13, [rax + PyTupleObject.ob_item]
    mov rcx, [rax + PyTupleObject.ob_size]
    mov [rbp - DSQ_COUNT], rcx
    lea rdi, [rcx + 40]         ; sign, "sNaN", 'E' and an int64 fit in 40
    call ap_malloc
    mov r12, rax
    mov rcx, [rbp - DSQ_SIGN]
    mov [rax], cl
    lea r14, [rax + 1]          ; where the next character goes
    cmp qword [rbp - DSQ_KIND], 0
    je .coefficient
    mov rcx, [rbp - DSQ_EXP]
.special:
    mov al, [rcx]
    test al, al
    jz .coefficient
    mov [r14], al
    inc r14
    inc rcx
    jmp .special
.coefficient:
    cmp qword [rbp - DSQ_COUNT], 0
    jne .first
    cmp qword [rbp - DSQ_KIND], 0
    jne .finish_text
    mov byte [r14], '0'         ; no digits at all: zero
    inc r14
    jmp .finish_text
.first:
    xor ebx, ebx
.digit:
    mov rdi, [r13 + rbx*8]
    V_IS_INT rdi, rax
    jae .digit_word
    call int_is_integer
    test eax, eax
    jz .bad_digits
    mov rdi, [r13 + rbx*8]
    call obj_as_c_long          ; err: told by edx
    test edx, edx
    jnz .fail
    jmp .digit_value
.digit_word:
    mov rax, rdi
    V_TO_I64 rax
.digit_value:
    cmp rax, 9
    ja .bad_digits
    cmp qword [rbp - DSQ_KIND], 2
    je .digit_next              ; an infinity's are only checked
    add al, '0'
    mov [r14], al
    inc r14
.digit_next:
    inc rbx
    cmp rbx, [rbp - DSQ_COUNT]
    jb .digit
.finish_text:
    cmp qword [rbp - DSQ_KIND], 0
    jne .terminate
    mov byte [r14], 'E'
    inc r14
    mov rax, [rbp - DSQ_EXP]
    test rax, rax
    jns .magnitude
    mov byte [r14], '-'
    inc r14
    neg rax
.magnitude:
    mov ecx, 10
    mov r8, rax
.count:                         ; one place for each digit, and the first
    inc r14
    xor edx, edx
    div rcx
    test rax, rax
    jnz .count
    mov r9, r14
    mov rax, r8
.place:                         ; then the digits, from the last
    xor edx, edx
    div rcx
    add dl, '0'
    dec r9
    mov [r9], dl
    test rax, rax
    jnz .place
.terminate:
    mov byte [r14], 0
    mov rdi, [rbp - DSQ_TYPE]
    mov rsi, r12
    mov rdx, [rbp - DSQ_CTX]
    mov rcx, [rbp - DSQ_EXACT]
    call dec_from_cstr          ; err: 0 is the answer then
    mov rbx, rax
    jmp .free
.not_seq:
    FAIL exc_TypeError_type, "argument must be a tuple or list", .fail
.not_three:
    FAIL exc_ValueError_type, "argument must be a sequence of length 3", .fail
.bad_sign:
    FAIL exc_ValueError_type, "sign must be an integer with the value 0 or 1", .fail
.bad_special:
    FAIL exc_ValueError_type, "string argument in the third position must be 'F', 'n' or 'N'", .fail
.bad_exponent:
    FAIL exc_ValueError_type, "exponent must be an integer", .fail
.bad_digits:
    SET_EXC exc_ValueError_type, "coefficient must be a tuple of digits"
.fail:
    xor ebx, ebx
    test r12, r12
    jz .out
.free:
    mov rdi, r12
    call ap_free
.out:
    mov rdi, [rbp - DSQ_INNER]
    XDECREF_V rdi, rax
    mov rdi, [rbp - DSQ_OUTER]
    XDECREF_V rdi, rax
    mov rax, rbx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_from_seq

;; dec_ssize(rdi = a Value) -> rax = it as an int64, edx = 0
;; Fails: -1 in edx
DEF_FUNC dec_ssize, 8           ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    V_IS_INT rdi, rax
    jae .fits
    call int_is_integer
    test eax, eax
    jz .not_int
    mov rdi, rbx
    call int_fits_i64
    test eax, eax
    jz .large
.fits:
    mov rdi, rbx
    call int_to_i64
    xor edx, edx
    pop rbx
    leave
    ret
.not_int:
    FAIL exc_TypeError_type, "an integer is required", .fail
.large:
    SET_EXC exc_OverflowError_type, "Python int too large to convert to C ssize_t"
.fail:
    xor eax, eax
    mov edx, -1
    pop rbx
    leave
    ret
END_FUNC dec_ssize

;; dec_from_any(rdi = the type, rsi = a Value or 0, rdx = the Context)
;;   -> rax = a Decimal: what the constructor makes of it
;; Fails: 0
DFA_TYPE  equ 8
DFA_CTX   equ 16
DFA_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC dec_from_any, DFA_FRAME
    push rbx
    mov [rbp - DFA_TYPE], rdi
    mov [rbp - DFA_CTX], rdx
    mov rbx, rsi
    test rsi, rsi
    jz .zero
    DEC_CHECK rbx, .not_decimal
    mov rdi, [rbp - DFA_TYPE]
    mov rsi, rbx
    mov rdx, [rbp - DFA_CTX]
    pop rbx
    leave
    jmp dec_copy_as
.zero:
    mov rbx, V_INT(0)
    jmp .int
.not_decimal:
    mov rdi, rbx
    call dec_kind
    cmp eax, DK_STR
    je .str
    cmp eax, DK_INT
    je .int
    cmp eax, DK_SEQ
    je .seq
    cmp eax, DK_FLOAT
    jne .bad
    mov rdi, [rbp - DFA_CTX]
    mov esi, DC_FLOAT_OP
    call dec_signal
    test eax, eax
    jnz .fail
    mov rdi, [rbp - DFA_TYPE]
    mov rsi, rbx
    mov rdx, [rbp - DFA_CTX]
    pop rbx
    leave
    jmp dec_from_float_exact
.str:
    mov rdi, [rbp - DFA_TYPE]
    mov rsi, rbx
    mov rdx, [rbp - DFA_CTX]
    mov ecx, 1
    pop rbx
    leave
    jmp dec_from_str
.int:
    mov rdi, [rbp - DFA_TYPE]
    mov rsi, rbx
    mov rdx, [rbp - DFA_CTX]
    mov ecx, 1
    pop rbx
    leave
    jmp dec_from_int
.seq:
    mov rdi, [rbp - DFA_TYPE]
    mov rsi, rbx
    mov rdx, [rbp - DFA_CTX]
    mov ecx, 1
    pop rbx
    leave
    jmp dec_from_seq
.bad:
    mov rdi, rbx
    call dec_unsupported
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC dec_from_any

;; dec_kind(rdi = a Value that is not a Decimal) -> eax = DK_*
DK_OTHER equ 0
DK_STR   equ 1
DK_INT   equ 2
DK_SEQ   equ 3
DK_FLOAT equ 4
DEF_FUNC_LOCAL dec_kind, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    V_TEST_PTR rdi, rax
    ja .not_str
    mov rax, [rdi + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, .not_str
    mov eax, DK_STR
    jmp .out
.not_str:
    mov rdi, rbx
    call int_is_integer
    test eax, eax
    mov eax, DK_INT
    jnz .out
    mov rdi, rbx
    call dec_is_seq
    test eax, eax
    mov eax, DK_SEQ
    jnz .out
    mov rdi, rbx
    call dec_is_float
    neg eax
    and eax, DK_FLOAT
.out:
    pop rbx
    leave
    ret
END_FUNC dec_kind

;; dec_unsupported(rdi = a Value) -> rax = 0, with the TypeError set
DEF_FUNC_LOCAL dec_unsupported
    mov rdx, rdi
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "conversion from %T to Decimal is not supported"
    call exc_format
    xor eax, eax
    leave
    ret
END_FUNC dec_unsupported

;; dec_create(rdi = a Value or 0, rsi = the Context) -> rax = a Decimal: what
;;   context.create_decimal() makes of it
;; Fails: 0
DCE_CTX   equ 8
DCE_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC dec_create, DCE_FRAME
    push rbx
    mov [rbp - DCE_CTX], rsi
    mov rbx, rdi
    test rdi, rdi
    jz .zero
    DEC_CHECK rbx, .not_decimal
    test byte [rbx + PyDecimal.mpd + Mpd.flags], MPD_NAN | MPD_SNAN
    jz .apply
    mov rcx, [rbp - DCE_CTX]
    movsxd rax, dword [rcx + PyDecContext.ctx + MpdCtx.clamp]
    neg rax
    add rax, [rcx + PyDecContext.ctx + MpdCtx.prec]
    cmp [rbx + PyDecimal.mpd + Mpd.digits], rax
    jg .payload
.apply:
    mov rdi, rbx
    mov rsi, [rbp - DCE_CTX]
    pop rbx
    leave
    jmp dec_apply
.payload:
    ; A NaN with more digits to it than the context has room for
    mov rdi, rcx
    mov esi, DC_CONV_SYNTAX
    call dec_signal
    test eax, eax
    jnz .fail
    call dec_alloc
    mov rbx, rax
    lea rdi, [rax + PyDecimal.mpd]
    xor esi, esi
    mov edx, MPD_NAN
    call mpd_setspecial
    mov rax, rbx
    pop rbx
    leave
    ret
.zero:
    mov rbx, V_INT(0)
    jmp .int
.not_decimal:
    mov rdi, rbx
    call dec_kind
    cmp eax, DK_STR
    je .str
    cmp eax, DK_INT
    je .int
    cmp eax, DK_SEQ
    je .seq
    cmp eax, DK_FLOAT
    jne .bad
    mov rdi, [rbp - DCE_CTX]
    mov esi, DC_FLOAT_OP
    call dec_signal
    test eax, eax
    jnz .fail
    mov rdi, rbx
    mov rsi, [rbp - DCE_CTX]
    pop rbx
    leave
    jmp dec_from_float
.str:
    lea rdi, [rel decimal_type]
    mov rsi, rbx
    mov rdx, [rbp - DCE_CTX]
    xor ecx, ecx
    pop rbx
    leave
    jmp dec_from_str
.int:
    lea rdi, [rel decimal_type]
    mov rsi, rbx
    mov rdx, [rbp - DCE_CTX]
    xor ecx, ecx
    pop rbx
    leave
    jmp dec_from_int
.seq:
    lea rdi, [rel decimal_type]
    mov rsi, rbx
    mov rdx, [rbp - DCE_CTX]
    xor ecx, ecx
    pop rbx
    leave
    jmp dec_from_seq
.bad:
    mov rdi, rbx
    call dec_unsupported
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC dec_create

;; dec_operand(rdi = a Value, rsi = the Context) -> rax = it as a Decimal, owned
;; Fails: 0?
;; Only an int converts.  Anything else is declined, with nothing set.
DOP_RBX   equ 16                ; the caller's, under the frame
DOP_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC dec_operand, DOP_FRAME
    push rbx
    mov rbx, rdi
    V_IS_INT rdi, rax
    jae .int
    push rsi
    push rsi
    DEC_CHECK rbx, .not_decimal
    INCREF rbx
    mov rax, rbx
    mov rbx, [rbp - DOP_RBX]
    leave
    ret
.not_decimal:
    mov rdi, rbx
    call int_is_integer
    pop rsi
    pop rsi
    test eax, eax
    jz .declined
.int:
    mov rdx, rsi
    mov rsi, rbx
    lea rdi, [rel decimal_type]
    mov ecx, 1
    pop rbx
    leave
    jmp dec_from_int
.declined:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC dec_operand

;; dec_operand_needed(rdi = a Value, rsi = the Context) -> rax = it as a Decimal,
;;   owned
;; Fails: 0
DEF_FUNC dec_operand_needed, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call dec_operand            ; err: declined or raised, and both leave here
    test rax, rax
    jnz .out
    cmp qword [gs:ThreadState.current_exception], 0
    jne .out
    mov rdi, rbx
    call dec_unsupported
.out:
    pop rbx
    leave
    ret
END_FUNC dec_operand_needed

;; ############################################################################
;;                       FROM DECIMAL
;; ############################################################################

;; dec_text(rdi = a Decimal, rsi = the Context, for its capitals) -> rax = str()
;;   of it
;; Fails: 0
DTX_TEXT  equ 8
DTX_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC dec_text, DTX_FRAME
    push rbx
    mov edx, [rsi + PyDecContext.capitals]
    lea rsi, [rdi + PyDecimal.mpd]
    lea rdi, [rbp - DTX_TEXT]
    call mpd_to_sci_size
    mov rdi, [rbp - DTX_TEXT]
    mov rsi, rax
    pop rbx
    leave
    jmp dec_take_text
END_FUNC dec_text

;; dec_take_text(rdi = text libmpdec allocated, rsi = its length, or negative)
;;   -> rax = it as a str; the text is freed
;; Fails: 0
DEF_FUNC dec_take_text, 8       ; + 1 push = 16, 16-aligned
    push rbx
    test rsi, rsi
    js .memory
    mov rbx, rdi
    call str_new
    mov rdi, rbx
    mov rbx, rax
    call [rel mpd_free]
    mov rax, rbx
    pop rbx
    leave
    ret
.memory:
    pop rbx
    leave
    jmp dec_no_memory
END_FUNC dec_take_text

;; dec_to_int(rdi = a Decimal, rsi = the Context, edx = a rounding)
;;   -> rax = int() of it, rounded that way
;; Fails: 0
DTI_SETTINGS equ MpdCtx_size
DTI_CTX      equ MpdCtx_size + 8
DTI_STATUS   equ MpdCtx_size + 16
DTI_FRAME    equ MpdCtx_size + 16 ; + 2 pushes = 80, 16-aligned
DEF_FUNC dec_to_int, DTI_FRAME
    push rbx
    push r12
    mov rbx, rdi
    movzx eax, byte [rdi + PyDecimal.mpd + Mpd.flags]
    test eax, MPD_SPECIAL
    jnz .special
    cmp qword [rdi + PyDecimal.mpd + Mpd.exp], 0
    jne .round
    cmp qword [rdi + PyDecimal.mpd + Mpd.len], 1
    jne .round
    mov rcx, [rdi + PyDecimal.mpd + Mpd.data]
    mov rdi, [rcx]
    test rdi, rdi
    js .round
    test eax, MPD_NEG
    jz .small
    neg rdi
.small:
    pop r12
    pop rbx
    leave
    jmp val_from_i64
.round:
    mov [rbp - DTI_CTX], rsi
    mov qword [rbp - DTI_STATUS], 0
    COPY_SETTINGS rbp - DTI_SETTINGS, rsi + PyDecContext.ctx
    mov [rbp - DTI_SETTINGS + MpdCtx.round], edx
    call mpd_qnew
    test rax, rax
    jz .memory
    mov r12, rax
    mov rdi, rax
    lea rsi, [rbx + PyDecimal.mpd]
    lea rdx, [rbp - DTI_SETTINGS]
    lea rcx, [rbp - DTI_STATUS]
    call mpd_qround_to_int
    mov rdi, [rbp - DTI_CTX]
    mov esi, [rbp - DTI_STATUS]
    call dec_signal
    test eax, eax
    jnz .trapped
    mov rdi, r12
    call dec_mpd_to_int         ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, r12
    call mpd_del
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.trapped:
    mov rdi, r12
    call mpd_del
    jmp .fail
.memory:
    call dec_no_memory
    jmp .fail
.special:
    test eax, MPD_INF
    jnz .infinity
    FAIL exc_ValueError_type, "cannot convert NaN to integer", .fail
.infinity:
    SET_EXC exc_OverflowError_type, "cannot convert Infinity to integer"
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_to_int

;; dec_mpd_to_int(rdi = an mpd_t holding a whole number, which may be changed)
;;   -> rax = the int
;; Fails: 0
DMI_NEG   equ 8
DMI_EXP   equ 16
DMI_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC dec_mpd_to_int, DMI_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov rcx, [rdi + Mpd.len]
    mov rdx, [rdi + Mpd.data]
    cmp qword [rdx + rcx*8 - 8], 0
    je .zero
    movzx eax, byte [rdi + Mpd.flags]
    and eax, MPD_NEG
    mov [rbp - DMI_NEG], rax
    mov rax, [rdi + Mpd.exp]
    mov [rbp - DMI_EXP], rax
    and byte [rdi + Mpd.flags], ~(MPD_NEG | MPD_SPECIAL)
    mov qword [rdi + Mpd.exp], 0
    mov esi, 1
    call mpd_to_sci             ; its digits: GMP's conversion is the quick one
    test rax, rax
    jz .memory
    mov r12, rax
    call int_new_gmp
    mov rbx, rax
    lea rdi, [rax + PyIntObject.mpz]
    mov rsi, r12
    mov edx, 10
    call __gmpz_set_str wrt ..plt
    cmp qword [rbp - DMI_NEG], 0
    je .shrink
    neg dword [rbx + PyIntObject.size]
.shrink:
    mov rdi, rbx
    call int_shrink
    mov rbx, rax
    mov rdi, r12
    call [rel mpd_free]
    cmp qword [rbp - DMI_EXP], 0
    je .done
    mov rdi, rbx
    mov rsi, [rbp - DMI_EXP]
    call int_times_power        ; err: 0 is the answer then
    pop r12
    pop rbx
    leave
    ret
.done:
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.zero:
    xor edi, edi
    pop r12
    pop rbx
    leave
    jmp val_from_i64
.memory:
    pop r12
    pop rbx
    leave
    jmp dec_no_memory
END_FUNC dec_mpd_to_int

;; int_ten_power(rdi = a count) -> rax = 10 to that power, an int Value
;; Fails: 0
DEF_FUNC int_ten_power, 8       ; + 1 push = 16, 16-aligned
    push rbx
    call val_from_i64
    mov rbx, rax
    mov edi, 10
    call val_from_i64
    mov rdi, rax
    mov rsi, rbx
    call int_power              ; err: too large a power is a MemoryError
    mov rdi, rbx
    mov rbx, rax
    DECREF_V rdi, rax
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC int_ten_power

;; int_times_power(rdi = an int Value, the reference taken, rsi = a count)
;;   -> rax = it times 10 to that power
;; Fails: 0
DEF_FUNC int_times_power
    push rbx
    push r12
    mov rbx, rdi
    mov rdi, rsi
    call int_ten_power
    xor r12d, r12d
    ERR_NULL .release
    mov r12, rax
    mov rdi, rbx
    mov rsi, rax
    call int_mul                ; err: 0 is the answer then
    mov rdi, r12
    mov r12, rax
    DECREF_V rdi, rax
.release:
    mov rdi, rbx
    DECREF_V rdi, rax
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC int_times_power

section .rodata
align 16
global dec_default_settings
dec_default_settings:           ; what Context() starts from
istruc MpdCtx
    at MpdCtx.prec,     dq 28
    at MpdCtx.emax,     dq 999999
    at MpdCtx.emin,     dq -999999
    at MpdCtx.traps,    dd DC_IEEE_INVALID | DC_DIV_ZERO | DC_OVERFLOW
    at MpdCtx.round,    dd RND_HALF_EVEN
    at MpdCtx.allcr,    dd 1
iend
global dec_max_settings
dec_max_settings:               ; room for anything libmpdec can hold
istruc MpdCtx
    at MpdCtx.prec,     dq MPD_MAX_PREC
    at MpdCtx.emax,     dq MPD_MAX_PREC
    at MpdCtx.emin,     dq -MPD_MAX_PREC
    at MpdCtx.round,    dd RND_HALF_EVEN
    at MpdCtx.allcr,    dd 1
iend
; In the order decimal's documentation and CPython's dicts have them
global dec_signal_bits
dec_signal_bits:
    dd DC_IEEE_INVALID, DC_FLOAT_OP, DC_DIV_ZERO, DC_OVERFLOW, DC_UNDERFLOW
    dd DC_SUBNORMAL, DC_INEXACT, DC_ROUNDED, DC_CLAMPED
dec_condition_bits:
    dd DC_INV_OP, DC_CONV_SYNTAX, DC_DIV_IMPOSS, DC_DIV_UNDEF, DC_INV_CONTEXT
    dd DC_FLOAT_OP, DC_DIV_ZERO, DC_OVERFLOW, DC_UNDERFLOW, DC_SUBNORMAL
    dd DC_INEXACT, DC_ROUNDED, DC_CLAMPED

section .bss
alignb 8
global dec_default_context
dec_default_context: resq 1     ; DefaultContext, once the module is made
global dec_context_var
dec_context_var:    resq 1      ; the ContextVar that holds the current context
global dec_signal_types
dec_signal_types:   resq SIGNAL_COUNT           ; by dec_signal_bits
global dec_condition_types
dec_condition_types: resq CONDITION_COUNT + SIGNAL_COUNT - 1 ; by dec_condition_bits
