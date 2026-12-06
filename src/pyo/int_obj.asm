; pyo/int_obj.asm - the heap integer object: allocation, views, normalisation
;
; A heap integer is one block:
;
;   +0   the object header (reference counts, owner, type)
;   +24  alloc (4)   always 0
;   +28  size  (4)   signed limb count; the sign is the integer's
;   +32  d     (8)   -> the limbs, which is +40 of this same block
;   +40  limbs       |size| of them, least significant first
;
; The three fields at +24 are, bit for bit, GMP's mpz_t, so any GMP function
; can READ an integer in place through [obj + PyIntObject.mpz].  alloc is 0,
; which GMP takes to mean "storage I do not own": if a legacy caller hands an
; integer to GMP as a DESTINATION, GMP allocates a buffer of its own and
; repoints d.  Such an object is "external"; it is still a valid integer, the
; view still reads it, and int_dealloc frees GMP's buffer.  int_shrink folds
; one back into the inline form.
;
; An integer is IMMUTABLE once returned, and the same value always has the
; same shape: an immediate when |v| < 2^50, otherwise the fewest limbs that
; hold it.  Nothing is ever promoted or converted in place, so a reader on
; another thread never sees a representation change under it.
;
; Blocks.  An integer of at most INT_INLINE_MAX limbs lives in a fixed
; PyIntObject_size block, recycled through the thread's free list.  A longer
; one is an exact-size ap_malloc block.  int_dealloc tells the two apart by
; the limb count alone, so int_finish must never leave a short count in a
; long block: it repacks when a result trims across that line.

%include "macros.inc"
%include "object.inc"

extern ap_malloc
extern ap_free
extern int_type
extern bool_type
extern tracemalloc_running
extern tracemalloc_record
extern __gmpz_clear
extern __gmpz_init

%ifdef INT_STRESS_BOX
INT_IMM_LIMIT equ INT_STRESS_BOX
%else
INT_IMM_LIMIT equ 1 << V_INT_SHIFT
%endif

INT_FREELIST_MAX equ 256

; Takes %3 when the magnitude %1 with sign mask %2 needs a heap integer, and
; falls through when it is an immediate.  The immediate range is not
; symmetric: [-2^50, 2^50).  Uses rax.
%macro INT_IMM_OR_HEAP 3
    mov rax, INT_IMM_LIMIT
    cmp %1, rax
    jb %%immediate
    ja %3
%ifdef INT_STRESS_BOX
    jmp %3                      ; the stress threshold is symmetric (val.asm)
%else
    test %2, %2
    jz %3                       ; +2^50 is boxed, -2^50 is the lowest immediate
%endif
%%immediate:
%endmacro

section .text

;; ============================================================================
;; int_alloc_raw() -> rax = PyIntObject_size bytes, uninitialised
;;
;; The fixed block, from this thread's free list when it has one.  A heap
;; integer is the shortest-lived object the interpreter makes: a loop whose
;; accumulator has passed +-2^50 allocates one per iteration and frees the
;; last.  -DNO_INT_FREELIST makes this a plain ap_malloc, for valgrind.
;; ============================================================================
DEF_FUNC_BARE int_alloc_raw
%ifndef NO_INT_FREELIST
    mov rdx, [gs:ThreadState.ts_self]
    mov rax, [rdx + ThreadState.ts_int_freelist]
    test rax, rax
    jz .malloc
    mov rcx, [rax]              ; a dead block's first word is the link
    mov [rdx + ThreadState.ts_int_freelist], rcx
    dec qword [rdx + ThreadState.ts_int_freelist_cnt]
    cmp dword [rel tracemalloc_running], 0
    jne .trace
    ret
.trace:
    mov rdi, rax
    mov esi, PyIntObject_size
    jmp tracemalloc_record
.malloc:
%endif
    push rbp
    mov rbp, rsp
    mov edi, PyIntObject_size
    call ap_malloc
    leave
    ret
END_FUNC int_alloc_raw

;; ============================================================================
;; int_alloc_cap(rdi = limbs) -> rax = a new integer object, rdx = its limbs
;;
;; Room for `limbs` limbs, the header filled in.  .size holds the CAPACITY
;; until int_finish replaces it with the count: that is how int_finish knows
;; which kind of block it was given.
;; ============================================================================
DEF_FUNC_BARE int_alloc_cap
    push rdi
    cmp rdi, INT_INLINE_MAX
    ja .long
    call int_alloc_raw
    jmp .init
.long:
    lea rdi, [rdi*8 + PyIntObject.limbs]
    call ap_malloc
.init:
    pop rdi
    INIT_OBJ_RC_S rax, rcx
    lea rcx, [rel int_type]
    mov [rax + PyObject.ob_type], rcx
    lea rdx, [rax + PyIntObject.limbs]
    mov [rax + PyIntObject.d], rdx
    shl rdi, 32
    mov [rax + PyIntObject.alloc], rdi      ; alloc = 0, size = the capacity
    ret
END_FUNC int_alloc_cap

;; ============================================================================
;; int_dealloc(rdi = PyIntObject*) -> nothing
;; ============================================================================
DEF_FUNC_BARE int_dealloc
    lea rax, [rdi + PyIntObject.limbs]
    cmp [rdi + PyIntObject.d], rax
    jne .external
    mov eax, [rdi + PyIntObject.size]
    mov ecx, eax
    neg ecx
    cmovs ecx, eax              ; the limb count
    cmp ecx, INT_INLINE_MAX
    ja .free                    ; an exact-size block
.recycle:
%ifndef NO_INT_FREELIST
    mov rdx, [gs:ThreadState.ts_self]
    mov rax, [rdx + ThreadState.ts_int_freelist_cnt]
    cmp rax, INT_FREELIST_MAX
    jae .free
    mov rcx, [rdx + ThreadState.ts_int_freelist]
    mov [rdi], rcx
    mov [rdx + ThreadState.ts_int_freelist], rdi
    inc qword [rdx + ThreadState.ts_int_freelist_cnt]
    ret
%endif
.free:
    jmp ap_free
.external:
    ; GMP wrote this one: the limbs are GMP's buffer, unless it never needed
    ; one.  The block may be either kind; the free list holds a longer one as
    ; happily as a fixed one.
    cmp dword [rdi + PyIntObject.alloc], 0
    je .recycle
    push rdi
    add rdi, PyIntObject.mpz
    call __gmpz_clear wrt ..plt
    pop rdi
    jmp .recycle
END_FUNC int_dealloc

;; ============================================================================
;; int_freelist_drain() -> nothing
;; Hand every block on this thread's free list back to ap_free.
;; ============================================================================
DEF_FUNC int_freelist_drain
    push rbx
    sub rsp, 8
    mov rbx, [gs:ThreadState.ts_self]
.loop:
    mov rdi, [rbx + ThreadState.ts_int_freelist]
    test rdi, rdi
    jz .done
    mov rax, [rdi]
    mov [rbx + ThreadState.ts_int_freelist], rax
    call ap_free
    jmp .loop
.done:
    mov qword [rbx + ThreadState.ts_int_freelist_cnt], 0
    add rsp, 8
    pop rbx
    leave
    ret
END_FUNC int_freelist_drain

;; ============================================================================
;; int_heap_sm2(rdi = low limb, rsi = high limb, rdx = sign mask)
;;   -> rax = a new heap integer of at most two limbs
;; Always a heap object, whatever the value: for the callers that need one.
;; ============================================================================
DEF_FUNC_BARE int_heap_sm2
    push rdi
    push rsi
    push rdx
    call int_alloc_raw
    pop rdx
    pop rsi
    pop rdi
    INIT_OBJ_RC_S rax, rcx
    lea rcx, [rel int_type]
    mov [rax + PyObject.ob_type], rcx
    lea rcx, [rax + PyIntObject.limbs]
    mov [rax + PyIntObject.d], rcx
    mov [rcx], rdi
    mov [rcx + 8], rsi
    xor ecx, ecx
    test rdi, rdi
    setnz cl
    mov edi, 2
    test rsi, rsi
    cmovnz ecx, edi             ; the limb count: 0, 1 or 2
    xor ecx, edx
    sub ecx, edx                ; signed
    shl rcx, 32
    mov [rax + PyIntObject.alloc], rcx      ; alloc = 0, size
    ret
END_FUNC int_heap_sm2

;; ============================================================================
;; int_heap_sm3(rdi = l0, rsi = l1, rdx = l2, rcx = sign mask)
;;   -> rax = a new 3-limb heap integer (caller guarantees l2 != 0)
;; Uses the fixed 64B block from ts_int_freelist inline (zero pushes on hit).
;; ============================================================================
global int_heap_sm3
DEF_FUNC_BARE int_heap_sm3
%ifndef NO_INT_FREELIST
    cmp dword [rel tracemalloc_running], 0
    jne .sm3_slow
    mov r8, [gs:ThreadState.ts_self]
    mov rax, [r8 + ThreadState.ts_int_freelist]
    test rax, rax
    jz .sm3_slow
    mov r9, [rax]
    mov [r8 + ThreadState.ts_int_freelist], r9
    dec qword [r8 + ThreadState.ts_int_freelist_cnt]
.sm3_init:
    INIT_OBJ_RC_S rax, r8
    lea r8, [rel int_type]
    mov [rax + PyObject.ob_type], r8
    lea r8, [rax + PyIntObject.limbs]
    mov [rax + PyIntObject.d], r8
    mov [r8], rdi
    mov [r8 + 8], rsi
    mov [r8 + 16], rdx
    mov r8d, 3
    xor r8d, ecx
    sub r8d, ecx
    shl r8, 32
    mov [rax + PyIntObject.alloc], r8       ; alloc = 0, size = +-3
    ret
.sm3_slow:
%endif
    push rbp
    mov rbp, rsp
    push rdi
    push rsi
    push rdx
    push rcx
    call int_alloc_raw
    pop rcx
    pop rdx
    pop rsi
    pop rdi
    leave
%ifndef NO_INT_FREELIST
    jmp .sm3_init
%else
    INIT_OBJ_RC_S rax, r8
    lea r8, [rel int_type]
    mov [rax + PyObject.ob_type], r8
    lea r8, [rax + PyIntObject.limbs]
    mov [rax + PyIntObject.d], r8
    mov [r8], rdi
    mov [r8 + 8], rsi
    mov [r8 + 16], rdx
    mov r8d, 3
    xor r8d, ecx
    sub r8d, ecx
    shl r8, 32
    mov [rax + PyIntObject.alloc], r8       ; alloc = 0, size = +-3
    ret
%endif
END_FUNC int_heap_sm3

;; ============================================================================
;; int_heap_sm4(rdi = l0, rsi = l1, rdx = l2, rcx = l3, r8 = sign mask)
;;   -> rax = a new 4-limb heap integer (caller guarantees l3 != 0)
;; ============================================================================
SM4_L0    equ 8
SM4_L1    equ 16
SM4_L2    equ 24
SM4_L3    equ 32
SM4_SIGN  equ 40
SM4_FRAME equ 48
global int_heap_sm4
DEF_FUNC int_heap_sm4, SM4_FRAME
    mov [rbp - SM4_L0], rdi
    mov [rbp - SM4_L1], rsi
    mov [rbp - SM4_L2], rdx
    mov [rbp - SM4_L3], rcx
    mov [rbp - SM4_SIGN], r8
    mov edi, PyIntObject.limbs + 32
    call ap_malloc
    INIT_OBJ_RC_S rax, rcx
    lea rcx, [rel int_type]
    mov [rax + PyObject.ob_type], rcx
    lea rcx, [rax + PyIntObject.limbs]
    mov [rax + PyIntObject.d], rcx
    mov rdi, [rbp - SM4_L0]
    mov [rcx], rdi
    mov rsi, [rbp - SM4_L1]
    mov [rcx + 8], rsi
    mov rdx, [rbp - SM4_L2]
    mov [rcx + 16], rdx
    mov rdi, [rbp - SM4_L3]
    mov [rcx + 24], rdi
    mov r8d, [rbp - SM4_SIGN]
    mov ecx, 4
    xor ecx, r8d
    sub ecx, r8d
    shl rcx, 32
    mov [rax + PyIntObject.alloc], rcx      ; alloc = 0, size = +-4
    leave
    ret
END_FUNC int_heap_sm4

;; ============================================================================
;; int_heap_sm5(rdi = l0, rsi = l1, rdx = l2, rcx = l3, r8 = l4, r9 = sign mask)
;;   -> rax = a new 5-limb heap integer (caller guarantees l4 != 0)
;; ============================================================================
SM5_L0    equ 8
SM5_L1    equ 16
SM5_L2    equ 24
SM5_L3    equ 32
SM5_L4    equ 40
SM5_SIGN  equ 48
SM5_FRAME equ 48
global int_heap_sm5
DEF_FUNC int_heap_sm5, SM5_FRAME
    mov [rbp - SM5_L0], rdi
    mov [rbp - SM5_L1], rsi
    mov [rbp - SM5_L2], rdx
    mov [rbp - SM5_L3], rcx
    mov [rbp - SM5_L4], r8
    mov [rbp - SM5_SIGN], r9
    mov edi, PyIntObject.limbs + 40
    call ap_malloc
    INIT_OBJ_RC_S rax, rcx
    lea rcx, [rel int_type]
    mov [rax + PyObject.ob_type], rcx
    lea rcx, [rax + PyIntObject.limbs]
    mov [rax + PyIntObject.d], rcx
    mov rdi, [rbp - SM5_L0]
    mov [rcx], rdi
    mov rsi, [rbp - SM5_L1]
    mov [rcx + 8], rsi
    mov rdx, [rbp - SM5_L2]
    mov [rcx + 16], rdx
    mov rdi, [rbp - SM5_L3]
    mov [rcx + 24], rdi
    mov rsi, [rbp - SM5_L4]
    mov [rcx + 32], rsi
    mov r8d, [rbp - SM5_SIGN]
    mov ecx, 5
    xor ecx, r8d
    sub ecx, r8d
    shl rcx, 32
    mov [rax + PyIntObject.alloc], rcx      ; alloc = 0, size = +-5
    leave
    ret
END_FUNC int_heap_sm5

;; ============================================================================
;; int_from_sm2(rdi = low limb, rsi = high limb, rdx = sign mask) -> rax = Value
;; The integer +-(rsi:rdi): an immediate when it fits, else a heap integer.
;; ============================================================================
DEF_FUNC_BARE int_from_sm2
    test rsi, rsi
    jnz int_heap_sm2
    INT_IMM_OR_HEAP rdi, rdx, int_heap_sm2
    xor rdi, rdx
    sub rdi, rdx
    mov rax, rdi
    add rax, [rel v_int_bias]
    ret
END_FUNC int_from_sm2

;; ============================================================================
;; int_new_compact(rdi = int64) -> rax = PyIntObject*
;; A heap integer for an int64, whatever its size.  (The name is the legacy
;; callers'.)
;; ============================================================================
DEF_FUNC_BARE int_new_compact
    mov rdx, rdi
    sar rdx, 63
    xor rdi, rdx
    sub rdi, rdx
    xor esi, esi
    jmp int_heap_sm2
END_FUNC int_new_compact

;; ============================================================================
;; int_from_i64_gmp(rdi = int64) -> rax = PyIntObject*
;; ============================================================================
DEF_FUNC_BARE int_from_i64_gmp
    jmp int_new_compact
END_FUNC int_from_i64_gmp

;; ============================================================================
;; smallint_to_pyint(rdi = int64) -> rax = PyIntObject*
;; ============================================================================
DEF_FUNC_BARE smallint_to_pyint
    jmp int_new_compact
END_FUNC smallint_to_pyint

;; ============================================================================
;; int_new_gmp() -> rax = PyIntObject*, a fresh integer GMP may write
;;
;; The fixed block with a live, empty mpz_t at .mpz: the one kind of integer
;; an mpz_* function may be given as its destination.  Whoever builds a result
;; in it ends with int_shrink, before anything else has seen the object.
;; ============================================================================
DEF_FUNC int_new_gmp, 8             ; + 1 push = 16, 16-aligned
    push rbx
    call int_alloc_raw
    mov rbx, rax
    INIT_OBJ_RC rbx
    lea rcx, [rel int_type]
    mov [rbx + PyObject.ob_type], rcx
    lea rdi, [rbx + PyIntObject.mpz]
    call __gmpz_init wrt ..plt
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC int_new_gmp


;; ============================================================================
;; int_from_limbs(rdi = limbs, rsi = signed count) -> rax = Value
;; A new integer with a COPY of the limbs.  The count need not be trimmed.
;; ============================================================================
DEF_FUNC int_from_limbs
    push rbx
    push r12
    push r13
    sub rsp, 8
    mov rdx, rsi
    sar rdx, 63                 ; the sign mask
    mov rcx, rsi
    xor rcx, rdx
    sub rcx, rdx                ; the count
.trim:
    test rcx, rcx
    jz .zero
    cmp qword [rdi + rcx*8 - 8], 0
    jne .trimmed
    dec rcx
    jmp .trim
.trimmed:
    cmp rcx, 2
    ja .copy
    mov esi, 0                  ; lint: flags -- the compare above is still read
    jb .one
    mov rsi, [rdi + 8]
.one:
    mov rdi, [rdi]
    add rsp, 8
    pop r13
    pop r12
    pop rbx
    leave
    jmp int_from_sm2
.copy:
    mov rbx, rdi
    mov r12, rcx
    mov r13, rdx
    mov rdi, rcx
    call int_alloc_cap
    cmp r12, 12
    jae .copy_block
    xor ecx, ecx
.copy_loop:
    mov rsi, [rbx + rcx*8]
    mov [rdx + rcx*8], rsi
    inc rcx
    cmp rcx, r12
    jb .copy_loop
    jmp .copied
.copy_block:
    mov rdi, rdx
    mov rsi, rbx
    mov rcx, r12
    rep movsq
.copied:
    xor r12, r13
    sub r12, r13
    mov [rax + PyIntObject.size], r12d
    jmp .ret
.zero:
    mov rax, V_INT(0)
.ret:
    add rsp, 8
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC int_from_limbs

;; ============================================================================
;; int_finish(rdi = object from int_alloc_cap, rsi = signed count) -> rax = Value
;;
;; Seals a result whose limbs have been written.  Trims leading zero limbs;
;; a value that fits an immediate frees the object and returns the immediate;
;; a short count in a long block is repacked into a fixed one.
;; ============================================================================
DEF_FUNC int_finish
    push rbx
    sub rsp, 8
    mov rbx, rdi
    mov rdx, rsi
    sar rdx, 63                 ; the sign mask
    mov rcx, rsi
    xor rcx, rdx
    sub rcx, rdx                ; the count
    INT_OBJ_LIMBS r8, rdi
.trim:
    test rcx, rcx
    jz .immediate
    cmp qword [r8 + rcx*8 - 8], 0
    jne .trimmed
    dec rcx
    jmp .trim
.trimmed:
    cmp rcx, 1
    jne .heap
    mov r9, [r8]
    INT_IMM_OR_HEAP r9, rdx, .heap
    jmp .immediate
.heap:
    cmp dword [rbx + PyIntObject.size], INT_INLINE_MAX
    jbe .keep
    cmp rcx, INT_INLINE_MAX
    jbe .repack
.keep:
    xor rcx, rdx
    sub rcx, rdx
    mov [rbx + PyIntObject.size], ecx
    mov rax, rbx
    jmp .ret
.immediate:
    xor eax, eax
    test rcx, rcx
    jz .have
    mov rax, [r8]
    xor rax, rdx
    sub rax, rdx
.have:
    add rax, [rel v_int_bias]
    mov [rsp], rax
    mov rdi, rbx
    call int_dealloc            ; .size still holds the capacity
    mov rax, [rsp]
    jmp .ret
.repack:
    mov rdi, r8
    xor rcx, rdx
    sub rcx, rdx
    mov rsi, rcx
    call int_from_limbs
    mov [rsp], rax
    mov rdi, rbx
    call int_dealloc
    mov rax, [rsp]
.ret:
    add rsp, 8
    pop rbx
    leave
    ret
END_FUNC int_finish

;; ============================================================================
;; int_shrink(rdi = PyIntObject*, owned) -> rax = Value, owned
;;
;; Normalises an integer a legacy path built through GMP, before anything else
;; has seen it.  A value the immediate range covers becomes the immediate and
;; the object is freed.  A result of up to INT_INLINE_MAX limbs is copied into
;; the object's own limb room and GMP's buffer is returned: the object every
;; such path allocates is the fixed block, so the room is there.  A longer
;; result stays in GMP's buffer, which reads exactly as an inline one does and
;; which int_dealloc knows how to free.
;; ============================================================================
DEF_FUNC int_shrink
    push rbx
    sub rsp, 8
    mov rbx, rdi
    movsxd rsi, dword [rdi + PyIntObject.size]
    mov rdi, [rdi + PyIntObject.d]
    mov rdx, rsi
    sar rdx, 63                 ; the sign mask
    mov rcx, rsi
    xor rcx, rdx
    sub rcx, rdx                ; the limb count
    cmp rcx, 1
    ja .heap
    jb .rebuild                 ; a heap zero
    mov r8, [rdi]
    INT_IMM_OR_HEAP r8, rdx, .heap
.rebuild:
    call int_from_limbs         ; the immediate
    mov [rsp], rax
    mov rdi, rbx
    call int_dealloc
    mov rax, [rsp]
    jmp .ret
.heap:
    lea rax, [rbx + PyIntObject.limbs]
    cmp rdi, rax
    je .keep                    ; already inline
    cmp rcx, INT_INLINE_MAX
    ja .keep                    ; long: GMP's buffer serves as it is
    mov r8, [rdi]
    mov [rax], r8
    cmp rcx, 2
    jb .adopted
    mov r8, [rdi + 8]
    mov [rax + 8], r8
    je .adopted                 ; (mov leaves the compare's flags alone)
    mov r8, [rdi + 16]
    mov [rax + 16], r8
.adopted:
    mov [rsp], rsi              ; the signed count, across the call
    cmp dword [rbx + PyIntObject.alloc], 0
    je .repoint
    lea rdi, [rbx + PyIntObject.mpz]
    call __gmpz_clear wrt ..plt
.repoint:
    mov rsi, [rsp]
    shl rsi, 32
    mov [rbx + PyIntObject.alloc], rsi      ; alloc = 0, size
    lea rax, [rbx + PyIntObject.limbs]
    mov [rbx + PyIntObject.d], rax
.keep:
    mov rax, rbx
.ret:
    add rsp, 8
    pop rbx
    leave
    ret
END_FUNC int_shrink

;; ============================================================================
;; int_view(rdi = Value, r8 = an 8-byte scratch slot)
;;   -> rax = the limbs, or 0 when the Value is not an integer
;;      rdx = the signed limb count
;;
;; The one way arithmetic reads an operand.  A heap integer answers with its
;; own limbs; an immediate's magnitude is written to the slot, which must stay
;; alive as long as the view is used.  A bool is its 0 or 1; an instance of an
;; int subclass is the integer it wraps.  Leaf: touches rax, rcx, rdx, rdi.
;; ============================================================================
DEF_FUNC_BARE int_view
.retry:
    V_IS_INT rdi, rax
    jae .immediate
    V_TEST_PTR rdi, rax
    ja .none
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel int_type]
    cmp rax, rcx
    je .exact
    lea rcx, [rel bool_type]
    cmp rax, rcx
    je .exact
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_INT_SUBCLASS
    jz .none
    mov rdi, [rdi + PyIntSubclassObject.int_value]
    jmp .retry
.exact:
    movsxd rdx, dword [rdi + PyIntObject.size]
    INT_OBJ_LIMBS rax, rdi
    ret
.immediate:
    sub rdi, [rel v_int_bias]
    mov rdx, rdi
    sar rdx, 63
    xor rdi, rdx
    sub rdi, rdx                ; the magnitude
    mov [r8], rdi
    mov rax, r8
    cmp rdi, 1
    sbb rcx, rcx
    not rcx                     ; 0 for a zero, else all ones
    or rdx, 1
    and rdx, rcx                ; -1, 0 or 1
    ret
.none:
    xor eax, eax
    ret
END_FUNC int_view

;; ============================================================================
;; int_unwrap(rdi = Value) -> rdi = payload, edx = INT_KIND_*
;;
;;   INT_KIND_NONE: not an integer; rdi is the Value, untouched.
;;   INT_KIND_I64:  rdi is the value, which fits an int64.
;;   INT_KIND_GMP:  rdi is the PyIntObject*, wider than an int64; read it
;;                  through [rdi + PyIntObject.mpz].
;;
;; For the paths that still compute through GMP.  Never writes the object.
;; ============================================================================
DEF_FUNC_BARE int_unwrap
.retry:
    V_IS_INT rdi, rax
    jae .immediate
    V_TEST_PTR rdi, rax
    ja .none
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel int_type]
    cmp rax, rcx
    je .exact
    lea rcx, [rel bool_type]
    cmp rax, rcx
    je .exact
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_INT_SUBCLASS
    jz .none
    mov rdi, [rdi + PyIntSubclassObject.int_value]
    jmp .retry
.exact:
    movsxd rax, dword [rdi + PyIntObject.size]
    lea ecx, [rax + 1]
    cmp ecx, 2
    ja .wide
    test eax, eax
    jz .zero
    INT_OBJ_LIMBS rcx, rdi
    mov rcx, [rcx]              ; the magnitude
    test eax, eax
    js .negative
    test rcx, rcx
    js .wide                    ; 2^63 or more
    mov rdi, rcx
    mov edx, INT_KIND_I64
    ret
.negative:
    mov rax, 0x8000000000000000
    cmp rcx, rax
    ja .wide
    neg rcx
    mov rdi, rcx
    mov edx, INT_KIND_I64
    ret
.zero:
    xor edi, edi
    mov edx, INT_KIND_I64
    ret
.immediate:
    V_TO_I64 rdi
    mov edx, INT_KIND_I64
    ret
.wide:
    mov edx, INT_KIND_GMP
    ret
.none:
    xor edx, edx
    ret
END_FUNC int_unwrap

;; ============================================================================
;; int_pos(rdi = Value) -> rax = Value, or NULL when it is not an integer
;; +x: the same exact int; a bool or a subclass instance gives the plain int.
;; ============================================================================
IP_SLOT  equ 8
IP_FRAME equ 16
DEF_FUNC int_pos, IP_FRAME
    mov rax, rdi
    V_IS_INT rax, rcx
    jae .ret
    V_TEST_PTR rax, rcx
    ja .not_int
    lea rcx, [rel int_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .wrapped
    INCREF rax
.ret:
    leave
    ret
.not_int:
    xor eax, eax
    leave
    ret
.wrapped:
    lea r8, [rbp - IP_SLOT]
    call int_view
    test rax, rax
    jz .ret
    mov rdi, rax
    mov rsi, rdx
    call int_from_limbs
    leave
    ret
END_FUNC int_pos
