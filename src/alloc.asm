; alloc.asm - Where memory comes from
;
; ap_malloc, ap_free and ap_realloc are the WHOLE funnel.  Nothing else in the
; tree calls libc malloc, free or realloc -- GMP and zlib allocate and free
; their own -- so every byte the interpreter owns passes through these three,
; and they are free to be something other than a libc wrapper.  They are: a
; size-class pool allocator over one contiguous reservation, with libc under
; it for anything over 512 bytes.  The long comment below is the design.
;
; Below the object model, like the rest of runtime.asm was: nothing here can
; allocate a Python object or raise a Python exception, and ap_malloc never
; returns NULL.  A size the running program chose is put to mem_fits first, which
; answers with a MemoryError.  Any other request that libc refuses is met from a
; reserve, and the eval loop raises the MemoryError at its next check of the
; breaker; only when the reserve is used up too is it a fatal_error.

%include "macros.inc"
%include "object.inc"
%include "syscall.inc"
%include "attach.inc"

extern fatal_error

extern malloc
extern free
extern realloc


;; ============================================================================
;; The pool allocator
;;
;; Every object apython builds is small and dies young.  A million iterations
;; of `[1, 2, 3, 4, 5]` allocate 124,000 blocks averaging 48 bytes with a peak
;; of 353 KB live; glibc malloc and free are 41.9% of that loop's instructions.
;; Nearly every type in the tree is under 144 bytes -- a list header is 40, a
;; dict 80, a bound method 32, a frame 120, and 16 more for anything that
;; carries a GC head.
;;
;; So: CPython's pymalloc, with two deliberate differences.
;;
;; ---- Ownership -------------------------------------------------------------
;;
;; A block carries NO header, so a pointer from the pools and a pointer from
;; libc are indistinguishable by inspection -- and ap_free is handed both,
;; because anything over 512 bytes still goes to libc.  CPython answers this
;; with `address_in_range`, a three-level radix tree over the arena-granular
;; address: three dependent loads on every free.
;;
;; It needs that because it takes address space in one-megabyte pieces
;; wherever mmap puts them.  We take it ONCE, as a single contiguous span, and
;; then the question is two instructions:
;;
;;     mov rax, rdi
;;     sub rax, [rel ap_span_base]
;;     cmp rax, [rel ap_span_len]      ; unsigned: one compare, two-sided
;;
;; against two globals that never leave L1, with no load from the freed page
;; at all.  And the offset that answers it is also the pool number, so the
;; free path gets its size class from the same subtraction.
;;
;; THREE INVARIANTS HOLD THAT UP.  They are not obvious and they are not
;; optional:
;;
;;   1. A pool, once carved, is NEVER unmapped, and ap_span_base is never
;;      rewritten.  Were a pool returned to the kernel, glibc could be handed
;;      the same addresses -- and then ap_free of a libc pointer would push it
;;      onto one of our free lists and hand it out again as a live object.
;;      Silent, and total.  The part of the span above the last pool may go
;;      (ap_span_give), and ap_span_len goes down BEFORE it does: whoever is
;;      given those addresses afterwards sees the new length.
;;
;;   2. Ownership and allocation are INDEPENDENT.  Running out of span must
;;      not clear ap_span_len: blocks handed out before it ran out have to
;;      keep being freed by us forever after.  ap_state gates allocation,
;;      ap_span_len gates ownership, and it always covers every carved pool.
;;
;;   3. ap_span_len is a variable, not a constant.  The binary is -no-pie at
;;      0x400000 with glibc's brk heap just above the bss, so ordinary libc
;;      pointers ARE numerically below a gigabyte; `cmp rax, SPAN` would claim
;;      them.
;;
;; ---- No pool header --------------------------------------------------------
;;
;; CPython puts a 48-byte header at the start of each pool holding its size
;; class, its own free list and a refcount.  Reaching it means reading the
;; first cache line of the pool that contains the block being freed -- with a
;; thousand live pools, a thousand different pages.
;;
;; Here a pool has no header.  One byte per pool in ap_pool_szidx says which
;; class it was carved for, and the free lists are per class and global.  A
;; thousand pools is a thousand BYTES of side table: sixteen cache lines,
;; permanently hot, and dense because pools are bump-carved in order.  Block
;; zero starts at the pool base, so every block is 16-aligned by construction
;; and `(offset & (POOL_SIZE-1)) % blocksize == 0` is an exact test for "this
;; is really the start of a block", which the checking build uses.
;;
;; The price is that a pool belongs to its class for life: a global free list
;; and pool recycling are mutually exclusive, because reclaiming a pool would
;; mean excising its blocks from a list that does not know where they came
;; from.  CPython's header exists to serve exactly that recycling.  Peak
;; memory becomes the sum over classes of each class's own peak rather than
;; the peak of the total; for a process that runs one script and exits, which
;; is every apython process, that is the right trade.  It also makes
;; ap_pool_szidx write-once, so a block's size is a stable property of its
;; address for the block's whole lifetime.
;; ============================================================================

;; --- size classes -----------------------------------------------------------
;; Small classes (szidx 0..31): n in 1..512, 16-byte stride (blocksize 16..512).
;; Medium classes (szidx 32..37): n in 513..2048, 256-byte stride (blocksize
;; 768..2048), covering strings, list buffers, and dict/set tables above 512 B
;; without falling into glibc's slow unsorted-bin path above tcache (1032 B).
;; 16-byte alignment because that is what glibc gives today and what gc_alloc's
;; 16-byte head has to preserve.
AP_ALIGN          equ 16
AP_ALIGN_SHIFT    equ 4
AP_SMALL_MAX      equ 512                   ; inclusive; 16-byte classes
AP_SMALL_NCLASSES equ AP_SMALL_MAX / AP_ALIGN ; 32
AP_MED_SHIFT      equ 8                     ; 256-byte medium stride
AP_MED_MAX        equ 2048                  ; inclusive; above this, libc
AP_MED_NCLASSES   equ (AP_MED_MAX - AP_SMALL_MAX) >> AP_MED_SHIFT ; 6
AP_NCLASSES       equ AP_SMALL_NCLASSES + AP_MED_NCLASSES ; 38

;; --- pools ------------------------------------------------------------------
AP_POOL_SHIFT    equ 14
AP_POOL_SIZE     equ 1 << AP_POOL_SHIFT     ; 16 KiB, CPython's POOL_SIZE
AP_LOCAL_MAX     equ 256                    ; per-thread free-list high-water mark
AP_BATCH         equ 128                    ; batch size for global spill/refill

;; --- the span ---------------------------------------------------------------
;; A ladder, biggest first.  MAP_NORESERVE is ignored under
;; vm.overcommit_memory=2, and RLIMIT_AS charges the whole reservation whatever
;; the flags say -- so a fixed gigabyte would turn a working build into "out of
;; memory" inside a container with `ulimit -v` set.  Any rung will do; none of
;; them means anything is wrong.
%ifdef AP_SPAN_TINY
AP_SPAN_TRY_0    equ 1 * 1024 * 1024        ; POOL_TINY=1: exhaust it on purpose
AP_SPAN_TRY_1    equ 1 * 1024 * 1024
AP_SPAN_TRY_2    equ 1 * 1024 * 1024
%else
AP_SPAN_TRY_0    equ 1024 * 1024 * 1024
AP_SPAN_TRY_1    equ  128 * 1024 * 1024
AP_SPAN_TRY_2    equ   16 * 1024 * 1024
%endif
AP_SPAN_MAX      equ 1024 * 1024 * 1024
AP_NPOOLS_MAX    equ AP_SPAN_MAX >> AP_POOL_SHIFT   ; 65536 bytes of side table

; ap_pool_szidx is sized from AP_SPAN_MAX and indexed by the pool number,
; which comes from whichever rung of the ladder was mapped.  Raising the first
; rung -- the obvious knob, three lines up -- without raising AP_SPAN_MAX
; would make ap_new_pool write past the end of that table and into whatever
; .bss follows it, with nothing wrong at the write and everything wrong later.
%if AP_SPAN_TRY_0 > AP_SPAN_MAX
%error "AP_SPAN_TRY_0 exceeds AP_SPAN_MAX: ap_pool_szidx would be indexed past its end"
%endif

;; Two pools of slop: one absorbs the alignment of the mmap base up to a pool
;; boundary, and one sits above the carve limit so that a word-at-a-time string
;; scanner reading past the last block of the last pool cannot walk off the
;; mapping.
AP_SPAN_SLOP     equ 2 * AP_POOL_SIZE

;; --- state ------------------------------------------------------------------
AP_UNINIT        equ 0
AP_ON            equ 1
AP_OFF           equ 2                      ; mmap failed, or switched off

;; --- mmap / madvise ---------------------------------------------------------
AP_PROT_READ     equ 1
AP_PROT_WRITE    equ 2
AP_MAP_PRIVATE   equ 0x02
AP_MAP_ANONYMOUS equ 0x20
AP_MAP_NORESERVE equ 0x4000
AP_MMAP_ERR_LIM  equ -4095                  ; a raw syscall answers -errno
AP_MADV_NOHUGEPAGE equ 15

;; --- the reserve ------------------------------------------------------------
AP_PIECE_SHIFT   equ 20                     ; what glibc maps to have a new heap
AP_PIECE         equ 1 << AP_PIECE_SHIFT    ; what one refusal by libc releases
MF_SLACK         equ 1 << 22                ; small objects that go with a big one
AP_PIECE_LIBC    equ 1                      ; in the address: malloc's, not mmap's
AP_PIECES_MAX    equ 64                     ; under a limit
AP_PIECES_USUAL  equ 64                     ; without one
AP_PIECE_LIMIT   equ 24                     ; a piece for each 16 MiB of RLIMIT_AS
AP_POLL_EVERY    equ 1024                   ; checks of the breaker, a power of two

;; The collector's table holds 8 bytes for each unreachable object, and the
;; smallest of those, a cell and its GC head, or an empty list, take about 80.
AP_TABLE_USUAL   equ 64 << 20
AP_TABLE_SHARE   equ 3                      ; in 32 parts of RLIMIT_AS

section .text

;; ap_address_limit() -> rax = RLIMIT_AS in bytes, all ones for none
AAL_BUF   equ 16            ; struct rlimit
AAL_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL ap_address_limit, AAL_FRAME
    mov qword [rbp - AAL_BUF], -1
    mov eax, SYS_getrlimit
    mov edi, 9                              ; RLIMIT_AS
    lea rsi, [rbp - AAL_BUF]
    syscall
    mov rax, [rbp - AAL_BUF]
    leave
    ret
END_FUNC ap_address_limit

;; ap_reserve_target() -> rax = how many pieces the reserve should have
DEF_FUNC_LOCAL ap_reserve_target
    call ap_address_limit
    cmp rax, -1
    je .unlimited
    shr rax, AP_PIECE_LIMIT
    mov ecx, AP_PIECES_MAX
    cmp rax, rcx
    cmova rax, rcx
    leave
    ret
.unlimited:
    mov eax, AP_PIECES_USUAL
    leave
    ret
END_FUNC ap_reserve_target

;; ============================================================================
;; ap_reserve_fill() -> eax = 1 when the reserve is whole; map the reserve, or what was used of it again
;;
;; At the start, and from the collector: that is when memory may have come back.
;; ============================================================================
DEF_FUNC ap_reserve_fill
    push rbx
    push r12
    call ap_reserve_target
    mov rbx, rax
    cmp [rel ap_reserve_pieces], rbx
    jae .arf_out
    lea rdi, [rel ap_global_lock]
    extern rt_mutex_lock
    call rt_mutex_lock

    ; All that is missing at once, or piece by piece.
    mov r12, [rel ap_reserve_pieces]
    sub r12, rbx
    jae .arf_unlock
    neg r12
    xor edi, edi
    mov rsi, r12
    shl rsi, AP_PIECE_SHIFT
    xor edx, edx                            ; PROT_NONE
    mov r10d, AP_MAP_PRIVATE | AP_MAP_ANONYMOUS | AP_MAP_NORESERVE
    mov r8, -1
    xor r9d, r9d
    mov eax, SYS_mmap
    syscall
    cmp rax, AP_MMAP_ERR_LIM
    jae .arf_piece
    mov rdx, [rel ap_reserve_pieces]
    lea rcx, [rel ap_reserve]
.arf_record:
    mov [rcx + rdx*8], rax
    add rax, AP_PIECE
    inc rdx
    cmp rdx, rbx
    jb .arf_record
    mov [rel ap_reserve_pieces], rbx
.arf_piece:
    mov r12, [rel ap_reserve_pieces]
    cmp r12, rbx
    jae .arf_unlock
    xor edi, edi
    mov esi, AP_PIECE
    xor edx, edx                            ; PROT_NONE
    mov r10d, AP_MAP_PRIVATE | AP_MAP_ANONYMOUS | AP_MAP_NORESERVE
    mov r8, -1
    xor r9d, r9d
    mov eax, SYS_mmap
    syscall
    cmp rax, AP_MMAP_ERR_LIM
    jb .arf_got
    ; What was freed may be libc's still, and then only libc can find it.
    mov edi, AP_PIECE
    call malloc wrt ..plt
    test rax, rax
    jz .arf_unlock                          ; no more for now
    or rax, AP_PIECE_LIBC
.arf_got:
    lea rcx, [rel ap_reserve]
    mov [rcx + r12*8], rax
    inc qword [rel ap_reserve_pieces]
    jmp .arf_piece
.arf_unlock:
    lea rdi, [rel ap_global_lock]
    extern rt_mutex_unlock
    call rt_mutex_unlock
.arf_out:
    xor eax, eax
    cmp [rel ap_reserve_pieces], rbx
    setae al
    pop r12
    pop rbx
    leave
    ret
END_FUNC ap_reserve_fill

;; ap_reserve_poll() -> nothing; from the eval breaker, while EB_LOW_MEMORY is
;;   set: try to fill the reserve now and then
DEF_FUNC ap_reserve_poll
    inc qword [gs:ThreadState.ts_reserve_polls]
    test qword [gs:ThreadState.ts_reserve_polls], AP_POLL_EVERY - 1
    jnz .arp_out
    call ap_reserve_fill
    test eax, eax
    jz .arp_out
    lock and qword [gs:ThreadState.ts_eval_breaker], ~EB_LOW_MEMORY
.arp_out:
    leave
    ret
END_FUNC ap_reserve_poll

;; ============================================================================
;; ap_memory_init() -> nothing; the reserve, and the collector's table
;; ============================================================================
DEF_FUNC ap_memory_init
    push rbx
    push rbx
    call ap_reserve_fill        ; err: what is missing is tried for again later
    call ap_table_map
    pop rbx
    pop rbx
    leave
    ret
END_FUNC ap_memory_init

;; ap_table_map() -> nothing; map the collector's region; without one it has to do
DEF_FUNC_LOCAL ap_table_map
    push rbx
    push rbx
    call ap_table_target
    mov rbx, rax
    xor edi, edi
    mov rsi, rax
    xor edx, edx                            ; PROT_NONE
    mov r10d, AP_MAP_PRIVATE | AP_MAP_ANONYMOUS | AP_MAP_NORESERVE
    mov r8, -1
    xor r9d, r9d
    mov eax, SYS_mmap
    syscall
    cmp rax, AP_MMAP_ERR_LIM
    jae .out
    mov [rel ap_table_base], rax
    mov [rel ap_table_size], rbx
.out:
    pop rbx
    pop rbx
    leave
    ret
END_FUNC ap_table_map

;; ap_table_target() -> rax = the size the collector's table should have
DEF_FUNC_LOCAL ap_table_target
    call ap_address_limit
    mov ecx, AP_TABLE_USUAL
    cmp rax, -1
    je .usual
    shr rax, 5
    imul rax, rax, AP_TABLE_SHARE
    and rax, -4096
    leave
    ret
.usual:
    mov rax, rcx
    leave
    ret
END_FUNC ap_table_target

;; ap_reserve_drop() -> nothing; give up one piece, of which there is one, with
;;   ap_global_lock held
DEF_FUNC_LOCAL ap_reserve_drop
    mov rcx, [rel ap_reserve_pieces]
    dec rcx
    mov [rel ap_reserve_pieces], rcx
    lea rax, [rel ap_reserve]
    mov rdi, [rax + rcx*8]
    test dil, AP_PIECE_LIBC
    jnz .libc
    mov esi, AP_PIECE
    mov eax, SYS_munmap
    syscall
    leave
    ret
.libc:
    xor rdi, AP_PIECE_LIBC
    call free wrt ..plt
    leave
    ret
END_FUNC ap_reserve_drop

;; ============================================================================
;; ap_span_give(rdi = bytes) -> eax = 1 when that much address space, or all
;;   there was, went back to the system from the top of the span; 0 for none
;;
;; The span is a reservation: under RLIMIT_AS what no pool has come to yet is
;; missing to everything else.
;; ============================================================================
DEF_FUNC ap_span_give
    push rbx
    push r12
    lea rbx, [rdi + AP_POOL_SIZE - 1]
    and rbx, ~(AP_POOL_SIZE - 1)
    xor r12d, r12d
    lea rdi, [rel ap_global_lock]
    call rt_mutex_lock
    cmp dword [rel ap_state], AP_ON
    jne .asg_out
    mov rdi, [rel ap_pool_end]
    mov rax, rdi
    sub rax, [rel ap_pool_next]
    cmp rbx, rax
    cmova rbx, rax
    test rbx, rbx
    jz .asg_out
    sub rdi, rbx
    mov [rel ap_pool_end], rdi
    mov rax, rdi
    sub rax, [rel ap_span_base]
    mov [rel ap_span_len], rax              ; before the unmapping: invariant 1
    add rdi, AP_POOL_SIZE                   ; the slop above the last pool stays
    mov rsi, rbx
    mov eax, SYS_munmap
    syscall
    inc r12d
.asg_out:
    lea rdi, [rel ap_global_lock]
    call rt_mutex_unlock
    mov eax, r12d
    pop r12
    pop rbx
    leave
    ret
END_FUNC ap_span_give

;; ============================================================================
;; ap_limit_changed() -> nothing; RLIMIT_AS may have come down
;;
;; What is only reserved is cut to what a process started under the limit would
;; have taken.  Otherwise the pools go on for a gigabyte past the limit, and
;; then nothing that is given back is enough.
;; ============================================================================
DEF_FUNC ap_limit_changed
    push rbx
    push rbx
    call ap_address_limit
    shr rax, 2
    mov rdi, [rel ap_pool_end]
    sub rdi, [rel ap_pool_next]
    sub rdi, rax
    jbe .alc_reserve
    call ap_span_give           ; err: 0 is a thread that took a pool just now
.alc_reserve:
    call ap_reserve_target
    mov rbx, rax
    lea rdi, [rel ap_global_lock]
    call rt_mutex_lock
.alc_piece:
    cmp [rel ap_reserve_pieces], rbx
    jbe .alc_unlock
    call ap_reserve_drop
    jmp .alc_piece
.alc_unlock:
    lea rdi, [rel ap_global_lock]
    call rt_mutex_unlock

    ; The table too, unless a collection is using it.
    mov eax, 1
    xchg eax, [rel ap_table_busy]
    test eax, eax
    jnz .alc_done
    mov rdi, [rel ap_table_base]
    mov rsi, [rel ap_table_size]
    mov qword [rel ap_table_base], 0
    mov qword [rel ap_table_size], 0
    test rsi, rsi
    jz .alc_table
    mov eax, SYS_munmap
    syscall
.alc_table:
    call ap_table_map
    mov dword [rel ap_table_busy], 0
.alc_done:
    pop rbx
    pop rbx
    leave
    ret
END_FUNC ap_limit_changed

;; ============================================================================
;; ap_more_memory(rdi = bytes) -> eax = 1 when asking libc again may work, 0 when
;;   there is nothing left to give it
;;
;; libc has refused: give it some of the span, or else a piece of the reserve,
;; and then this thread has a MemoryError coming.
;; ============================================================================
DEF_FUNC_LOCAL ap_more_memory
    push rbx
    push rbx
    add rdi, MF_SLACK
    call ap_span_give
    test eax, eax
    jnz .amm_out
    lea rdi, [rel ap_global_lock]
    call rt_mutex_lock
    xor ebx, ebx
    cmp qword [rel ap_reserve_pieces], 0
    je .amm_unlock
    call ap_reserve_drop
    lock or qword [gs:ThreadState.ts_eval_breaker], EB_NO_MEMORY | EB_LOW_MEMORY
    inc ebx
.amm_unlock:
    lea rdi, [rel ap_global_lock]
    call rt_mutex_unlock
    mov eax, ebx
.amm_out:
    pop rbx
    pop rbx
    leave
    ret
END_FUNC ap_more_memory

;; ============================================================================
;; ap_malloc_collector(rdi = bytes) -> rax = a block of libc's
;;
;; For the collector's tables.  When libc has no room there is a region mapped
;; for one of them, and after that the reserve, with no MemoryError to follow:
;; the collector makes room rather than taking it.  Give the block back to
;; ap_free_collector.
;; ============================================================================
DEF_FUNC ap_malloc_collector
    push rdi
    push rdi
    call malloc wrt ..plt
    test rax, rax
    jnz .out
    mov rdi, [rsp]
    cmp rdi, [rel ap_table_size]
    ja .reserve
    mov eax, 1
    xchg eax, [rel ap_table_busy]
    test eax, eax
    jnz .reserve
    mov rsi, [rel ap_table_size]
    mov rdi, [rel ap_table_base]
    mov edx, AP_PROT_READ | AP_PROT_WRITE
    mov eax, SYS_mprotect
    syscall
    test rax, rax
    mov rax, [rel ap_table_base]
    jz .out
    mov dword [rel ap_table_busy], 0
.reserve:
    xor edi, edi
    mov rsi, [rsp]
    call ap_realloc_collector
.out:
    leave
    ret
END_FUNC ap_malloc_collector

;; ap_free_collector(rdi = a block of ap_malloc_collector, or 0) -> nothing
DEF_FUNC ap_free_collector
    test rdi, rdi
    jz .out
    cmp rdi, [rel ap_table_base]
    je .table
    call free wrt ..plt
.out:
    leave
    ret
.table:
    mov rsi, [rel ap_table_size]
    mov edx, 4                              ; MADV_DONTNEED
    mov eax, SYS_madvise
    syscall
    mov dword [rel ap_table_busy], 0
    leave
    ret
END_FUNC ap_free_collector

;; ap_realloc_collector(rdi = block or 0, rsi = bytes) -> rax = the block, grown
ARC_BITS  equ 8
ARC_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC ap_realloc_collector, ARC_FRAME
    push rdi
    push rsi
    mov rax, [gs:ThreadState.ts_eval_breaker]
    mov [rbp - ARC_BITS], rax
.arc_ask:
    mov rdi, [rsp + 8]
    mov rsi, [rsp]
    call realloc wrt ..plt
    test rax, rax
    jz .arc_refused
    leave
    ret
.arc_refused:
    mov rdi, [rsp]
    call ap_more_memory
    test eax, eax
    jz .arc_oom
    test qword [rbp - ARC_BITS], EB_NO_MEMORY
    jnz .arc_ask
    lock and qword [gs:ThreadState.ts_eval_breaker], ~EB_NO_MEMORY
    jmp .arc_ask
.arc_oom:
    lea rdi, [rel ap_oom_msg]
    call fatal_error        ; never returns
END_FUNC ap_realloc_collector

;; ============================================================================
;; ap_span_create() -> rax = 1 if the pools are live, 0 if they never will be
;;
;; Runs at most once.  Everything about "is the allocator on" is decided here
;; and nowhere else, so the fast paths carry no test of their own -- an
;; all-zeroes table sends them down the cold path on its own.
;; ============================================================================
AS_WANT  equ 8              ; the span this rung is asking the kernel for
AS_LIMIT equ 16             ; a quarter of RLIMIT_AS, which no big rung may pass
AS_FRAME equ 16             ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL ap_span_create, AS_FRAME
    push rbx
    push r12

    mov eax, [rel ap_state]
    cmp eax, AP_UNINIT
    jne .asc_settled

%ifdef NO_POOL
    jmp .asc_off
%else
    ; PYTHONMALLOC=malloc|malloc_debug (validated in main_env_flags) or
    ; APYTHON_MALLOC=libc switches the pools off without a rebuild.
    cmp byte [rel ap_force_libc_malloc], 0
    jne .asc_off
    CSTRING rdi, "APYTHON_MALLOC"
    extern getenv
    call getenv
    test rax, rax
    jz .asc_ladder
    mov rdi, rax
    CSTRING rsi, "libc"
    extern ap_strcmp
    call ap_strcmp
    test eax, eax
    jz .asc_off

.asc_ladder:
    call ap_address_limit
    shr rax, 2
    mov [rbp - AS_LIMIT], rax
    ; Biggest first.  MAP_NORESERVE is ignored under vm.overcommit_memory=2,
    ; and RLIMIT_AS charges the whole reservation whatever the flags say, so a
    ; single fixed size would turn a working build into "out of memory" inside
    ; a container with `ulimit -v` set.  Any rung will do.
    xor r12d, r12d                          ; rung index
.asc_rung:
    cmp r12d, 3
    jae .asc_off
    lea rax, [rel ap_span_ladder]
    mov rbx, [rax + r12*8]
    inc r12d
    cmp r12d, 3
    je .asc_take                            ; the last rung, whatever the limit
    cmp rbx, [rbp - AS_LIMIT]
    ja .asc_rung
.asc_take:
    mov [rbp - AS_WANT], rbx

    lea rsi, [rbx + AP_SPAN_SLOP]           ; ask for the slop as well
    xor edi, edi                            ; let the kernel choose the address
    mov edx, AP_PROT_READ | AP_PROT_WRITE
    mov ecx, AP_MAP_PRIVATE | AP_MAP_ANONYMOUS | AP_MAP_NORESERVE
    mov r8, -1                              ; fd, ignored for anonymous
    xor r9d, r9d                            ; offset
    extern sys_mmap
    call sys_mmap
    cmp rax, AP_MMAP_ERR_LIM
    jae .asc_rung                           ; -errno, never -1; try the next

    ; A gigabyte of anonymous memory is transparent-hugepage eligible where
    ; THP is `always`, and then touching one 16 KiB pool would fault in two
    ; megabytes to back it.  Advice; a refusal changes nothing.
    mov rbx, rax                            ; the raw mapping
    mov rdi, rax
    mov rsi, [rbp - AS_WANT]
    add rsi, AP_SPAN_SLOP
    mov edx, AP_MADV_NOHUGEPAGE
    extern sys_madvise
    call sys_madvise

    ; Round the base up to a pool boundary -- that is what lets a block find
    ; its pool with a shift.  The slop above is what pays for it, and what
    ; keeps a word-at-a-time reader off the end of the mapping.
    lea rax, [rbx + AP_POOL_SIZE - 1]
    and rax, ~(AP_POOL_SIZE - 1)
    mov [rel ap_span_base], rax
    mov [rel ap_pool_next], rax
    mov rcx, [rbp - AS_WANT]
    add rax, rcx
    mov [rel ap_pool_end], rax
    ; LAST.  Nothing may see a length before the base is right.
    mov [rel ap_span_len], rcx

    mov dword [rel ap_state], AP_ON
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret
%endif

.asc_off:
    mov dword [rel ap_state], AP_OFF
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.asc_settled:
    xor eax, eax
    cmp dword [rel ap_state], AP_ON
    sete al
    pop r12
    pop rbx
    leave
    ret
END_FUNC ap_span_create

;; ============================================================================
;; ap_refill_or_new_pool(rdi = szidx) -> rax = 1 if that class now has room, else 0
;;
;; Cold, serialized by ap_global_lock.  First tries to pull up to AP_BATCH
;; blocks from ap_global_free[szidx] into the calling thread's local freelist;
;; otherwise carves a fresh 16 KiB pool off the span for this thread's bump ptr.
;; ============================================================================
DEF_FUNC_LOCAL ap_refill_or_new_pool
    push rbx
    push r12
    mov rbx, rdi                            ; szidx

    lea rdi, [rel ap_global_lock]
    call rt_mutex_lock

    ; 1. Try refilling up to AP_BATCH blocks from ap_global_free[szidx].
    lea r12, [rel ap_global_free]
    mov rax, [r12 + rbx*8]
    test rax, rax
    jz .arnp_carve_pool

    ; Walk up to AP_BATCH nodes starting at head = rax.
    mov rdx, rax                            ; head
    mov rsi, rax                            ; tail
    mov ecx, 1
.arnp_take:
    cmp ecx, AP_BATCH
    jae .arnp_take_done
    mov r8, [rsi]
    test r8, r8
    jz .arnp_take_done
    mov rsi, r8
    inc ecx
    jmp .arnp_take
.arnp_take_done:
    mov r8, [rsi]                           ; remainder for ap_global_free
    mov [r12 + rbx*8], r8
    mov r10, [gs:ThreadState.ts_self]
    mov r9, [r10 + ThreadState.ts_sc_free + rbx*8]
    mov [rsi], r9
    mov [r10 + ThreadState.ts_sc_free + rbx*8], rdx
    add [r10 + ThreadState.ts_sc_free_count + rbx*4], ecx

    lea rdi, [rel ap_global_lock]
    call rt_mutex_unlock
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret

.arnp_carve_pool:
    cmp dword [rel ap_state], AP_ON
    je .arnp_have_span
    call ap_span_create
    test eax, eax
    jz .arnp_none

.arnp_have_span:
    mov rax, [rel ap_pool_next]
    lea rcx, [rax + AP_POOL_SIZE]
    cmp rcx, [rel ap_pool_end]
    ja .arnp_none                           ; span used up; libc from here on
    mov [rel ap_pool_next], rcx

    ; poolno = (pool - span_base) >> POOL_SHIFT.  Written once, never rewritten,
    ; which is what makes a block's size a property of its address.
    mov rdx, rax
    sub rdx, [rel ap_span_base]
    shr rdx, AP_POOL_SHIFT
    lea rsi, [rel ap_pool_szidx]
    mov [rsi + rdx], bl

    ; Hand the fresh pool to the calling thread's private bump pointer.
    mov r10, [gs:ThreadState.ts_self]
    mov [r10 + ThreadState.ts_sc_bump + rbx*8], rax
    mov [r10 + ThreadState.ts_sc_bump_end + rbx*8], rcx

    lea rdi, [rel ap_global_lock]
    call rt_mutex_unlock
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret

.arnp_none:
    lea rdi, [rel ap_global_lock]
    call rt_mutex_unlock
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC ap_refill_or_new_pool

;; ============================================================================
;; ap_spill_batch(rdi = szidx) -> nothing
;;
;; Cold.  Detaches AP_BATCH blocks from this thread's local freelist for szidx
;; and prepends them to ap_global_free[szidx] under ap_global_lock.
;; ============================================================================
DEF_FUNC_LOCAL ap_spill_batch
    push rbx
    push r12
    push r13
    sub rsp, 8
    mov rbx, rdi                            ; szidx
    mov r10, [gs:ThreadState.ts_self]
    mov r12, [r10 + ThreadState.ts_sc_free + rbx*8] ; head of batch
    test r12, r12
    jz .asb_done

    mov r13, r12                            ; tail of batch
    mov ecx, 1
.asb_walk:
    cmp ecx, AP_BATCH
    jae .asb_cut
    mov rax, [r13]
    test rax, rax
    jz .asb_cut
    mov r13, rax
    inc ecx
    jmp .asb_walk
.asb_cut:
    mov rax, [r13]                          ; remainder stays local
    mov [r10 + ThreadState.ts_sc_free + rbx*8], rax
    sub [r10 + ThreadState.ts_sc_free_count + rbx*4], ecx

    lea rdi, [rel ap_global_lock]
    call rt_mutex_lock
    lea rax, [rel ap_global_free]
    mov rdx, [rax + rbx*8]
    mov [r13], rdx
    mov [rax + rbx*8], r12
    lea rdi, [rel ap_global_lock]
    call rt_mutex_unlock

.asb_done:
    add rsp, 8
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC ap_spill_batch

;; ============================================================================
;; ap_block_size(rdi = ptr) -> rax = the block's size, or 0 if it is not ours
;;
;; For the self-test and the checking build.  This is a property of the
;; ADDRESS: because a pool never changes class, the answer is the same for as
;; long as the block exists, and the same again if the address is handed out
;; anew.
;; ============================================================================
global ap_block_size
DEF_FUNC_BARE ap_block_size
    mov rax, rdi
    sub rax, [rel ap_span_base]
    cmp rax, [rel ap_span_len]
    jae .abs_not_ours
    shr rax, AP_POOL_SHIFT
    lea rcx, [rel ap_pool_szidx]
    movzx eax, byte [rcx + rax]
    lea rcx, [rel ap_class_size]
    mov eax, [rcx + rax*4]
    ret
.abs_not_ours:
    xor eax, eax
    ret
END_FUNC ap_block_size

;; ============================================================================
;; ap_malloc(rdi = size) -> rax = a block of at least that many bytes
;;
;; Never returns NULL: out of memory is fatal_error.  16-byte aligned.
;; Lock-free per-thread fast path (zero gs: stores via ts_self base reg).
;; ============================================================================
DEF_FUNC_BARE ap_malloc
    extern tracemalloc_running
    extern tracemalloc_malloc
    cmp dword [rel tracemalloc_running], 0
    jne tracemalloc_malloc
END_FUNC ap_malloc

;; ap_malloc_raw(rdi = size) -> allocation without a tracing callback
DEF_FUNC_BARE ap_malloc_raw
%ifndef NO_POOL
    lea rax, [rdi - 1]
    cmp rax, AP_SMALL_MAX - 1
    ja .aml_big
    shr rax, AP_ALIGN_SHIFT                 ; szidx 0..31
.aml_dispatch:
    mov r10, [gs:ThreadState.ts_self]
    lea rcx, [r10 + ThreadState.ts_sc_free + rax*8]
    mov rdx, [rcx]
    test rdx, rdx
    jz .aml_carve
    mov r8, [rdx]
    mov [rcx], r8
    dec dword [r10 + ThreadState.ts_sc_free_count + rax*4]
    inc qword [r10 + ThreadState.ts_alloc_live]
    mov rax, rdx
    ret

.aml_carve:
    lea rdx, [rel ap_class_size]
    mov edx, [rdx + rax*4]                  ; blocksize
    lea rcx, [r10 + ThreadState.ts_sc_bump + rax*8]
    mov r8, [rcx]
    lea r9, [r8 + rdx]
    cmp r9, [r10 + ThreadState.ts_sc_bump_end + rax*8]
    ja .aml_newpool                         ; also the uninitialised case
    mov [rcx], r9
    inc qword [r10 + ThreadState.ts_alloc_live]
    mov rax, r8
    ret

.aml_newpool:
    push rbp
    mov rbp, rsp
    push rdi
    push rdi                                ; 16-byte aligned
    mov rdi, rax                            ; szidx
    call ap_refill_or_new_pool
    pop rdi
    pop rdi
    pop rbp
    test eax, eax
    jz .aml_libc
    jmp ap_malloc_raw

.aml_big:
    test rdi, rdi
    jz .aml_zero
    cmp rax, AP_MED_MAX - 1
    ja .aml_libc
    sub rax, AP_SMALL_MAX                   ; (size - 513) in 0..1535
    shr rax, AP_MED_SHIFT                   ; 0..5
    add eax, AP_SMALL_NCLASSES              ; szidx 32..37
    jmp .aml_dispatch
.aml_zero:
    mov edi, AP_ALIGN
    jmp ap_malloc_raw
%endif

.aml_libc:
    push rbp
    mov rbp, rsp
    push rdi
    push rdi
.aml_ask:
    call malloc wrt ..plt
    test rax, rax
    jz .aml_refused
    mov r10, [gs:ThreadState.ts_self]
    inc qword [r10 + ThreadState.ts_alloc_live]
    leave
    ret
.aml_refused:
    mov rdi, [rsp]
    call ap_more_memory
    mov rdi, [rsp]
    test eax, eax
    jnz .aml_ask
    lea rdi, [rel ap_oom_msg]
    call fatal_error        ; never returns
END_FUNC ap_malloc_raw

;; ============================================================================
;; mem_has(rdi = bytes) -> eax = 1 when the system can give that much more, or 0
;; Clobbers: rax, rcx
;;
;; For a size that comes from the program being run: bytes(n), s.ljust(n),
;; os.read(fd, n), a length in a pickle, a list that has doubled again.
;; ap_malloc cannot fail, so this is asked first.  mem_fits is the same with a
;; MemoryError for the 0.  Below MEM_ASK the answer is yes without asking; above
;; it the kernel is asked by mapping that much and giving it back, which costs
;; far less than filling it will.  The size is taken as unsigned, so a negative
;; one is refused.
;; ============================================================================
MF_RDI      equ 8
MF_RSI      equ 16
MF_RDX      equ 24
MF_R8       equ 32
MF_R9       equ 40
MF_R10      equ 48
MF_R11      equ 56
MF_FRAME    equ 64              ; + 0 pushes = 64, 16-aligned
DEF_FUNC mem_has, MF_FRAME
    mov eax, 1
    cmp rdi, MEM_ASK
    ja .ask
    leave
    ret
.ask:
    mov [rbp - MF_RDI], rdi
    mov [rbp - MF_RSI], rsi
    mov [rbp - MF_RDX], rdx
    mov [rbp - MF_R8], r8
    mov [rbp - MF_R9], r9
    mov [rbp - MF_R10], r10
    mov [rbp - MF_R11], r11
    mov rsi, rdi
    shr rdi, 47
    jnz .refuse
    add rsi, MF_SLACK
    mov [rbp - MF_FRAME], rsi
.map:
    xor edi, edi
    mov edx, 3                  ; PROT_READ | PROT_WRITE
    mov r10d, 0x22              ; MAP_PRIVATE | MAP_ANONYMOUS
    mov r8, -1
    xor r9d, r9d
    mov eax, SYS_mmap
    syscall
    cmp rax, -4095
    jae .give
    mov rdi, rax
    mov rsi, [rbp - MF_FRAME]
    mov eax, SYS_munmap
    syscall
    mov eax, 1
.out:
    mov rdi, [rbp - MF_RDI]
    mov rsi, [rbp - MF_RSI]
    mov rdx, [rbp - MF_RDX]
    mov r8, [rbp - MF_R8]
    mov r9, [rbp - MF_R9]
    mov r10, [rbp - MF_R10]
    mov r11, [rbp - MF_R11]
    leave
    ret
.give:
    call ap_address_limit       ; without a limit, or past it, giving is no help
    cmp rax, -1
    je .refuse
    mov rdi, [rbp - MF_FRAME]
    cmp rdi, rax
    ja .refuse
    call ap_span_give
    mov rsi, [rbp - MF_FRAME]
    test eax, eax
    jnz .map
.refuse:
    ; No room for a new mapping.  There may be a free block in libc's heap.
    mov rdi, [rbp - MF_RDI]
    xor eax, eax
    test rdi, rdi
    js .out                     ; more than there can be
    call malloc wrt ..plt
    test rax, rax
    jz .out
    mov rdi, rax
    call free wrt ..plt
    mov eax, 1
    jmp .out
END_FUNC mem_has

;; mem_fits(rdi = bytes) -> rax = 1 when the system can give that much more
;; Fails: 0
;; Clobbers: rax, rcx
DEF_FUNC mem_fits, MF_FRAME
    mov eax, 1
    cmp rdi, MEM_ASK
    ja .ask
    leave
    ret
.ask:
    call mem_has
    test eax, eax
    jnz .out
    mov [rbp - MF_RDI], rdi
    mov [rbp - MF_RSI], rsi
    mov [rbp - MF_RDX], rdx
    mov [rbp - MF_R8], r8
    mov [rbp - MF_R9], r9
    mov [rbp - MF_R10], r10
    mov [rbp - MF_R11], r11
    extern exc_MemoryError_type
    extern set_exception
    SET_EXC exc_MemoryError_type, ""
    mov rdi, [rbp - MF_RDI]
    mov rsi, [rbp - MF_RSI]
    mov rdx, [rbp - MF_RDX]
    mov r8, [rbp - MF_R8]
    mov r9, [rbp - MF_R9]
    mov r10, [rbp - MF_R10]
    mov r11, [rbp - MF_R11]
    xor eax, eax
.out:
    leave
    ret
END_FUNC mem_fits

;; mem_fits_values(rdi = how many Values) -> rax = 1 when there is room for them
;; Fails: 0
;; Clobbers: rax, rcx
DEF_FUNC mem_fits_values
    push rdi
    push rdi
    mov rcx, rdi
    shr rcx, 60
    mov rcx, -1
    lea rdi, [rdi*8]
    cmovnz rdi, rcx
    call mem_fits               ; err: 0 is this one's too
    pop rdi
    pop rdi
    leave
    ret
END_FUNC mem_fits_values

;; ============================================================================
;; ap_free(rdi = ptr) -> void
;;
;; NULL-safe.  Lock-free push onto this thread's size-class freelist (valid
;; for any pool block allocated by any thread because pools are class-for-life).
;; Spills AP_BATCH blocks to ap_global_free once local count hits AP_LOCAL_MAX.
;; ============================================================================
DEF_FUNC_BARE ap_free
    extern tracemalloc_free
    cmp dword [rel tracemalloc_running], 0
    jne tracemalloc_free
END_FUNC ap_free

;; ap_free_raw(rdi = pointer) -> nothing, without a tracing callback
DEF_FUNC_BARE ap_free_raw
    test rdi, rdi
    jz .afr_done
    mov r10, [gs:ThreadState.ts_self]
    dec qword [r10 + ThreadState.ts_alloc_live]
%ifndef NO_POOL
    mov rax, rdi
    sub rax, [rel ap_span_base]
    cmp rax, [rel ap_span_len]
    jae .afr_libc
    shr rax, AP_POOL_SHIFT
    lea rcx, [rel ap_pool_szidx]
    movzx eax, byte [rcx + rax]             ; szidx
    lea rcx, [r10 + ThreadState.ts_sc_free + rax*8]
    mov rdx, [rcx]
    mov [rdi], rdx
    mov [rcx], rdi
    mov edx, [r10 + ThreadState.ts_sc_free_count + rax*4]
    inc edx
    mov [r10 + ThreadState.ts_sc_free_count + rax*4], edx
    cmp edx, AP_LOCAL_MAX
    jae .afr_spill
    ret
.afr_spill:
    mov rdi, rax
    jmp ap_spill_batch
.afr_libc:
%endif
    jmp free wrt ..plt
.afr_done:
    ret
END_FUNC ap_free_raw

;; ============================================================================
;; ap_live_blocks() -> rax = blocks handed out and not yet freed
;;
;; O(num_threads): sums ap_exited_live + ts_alloc_live across all live
;; ThreadStates under tstate_list_lock.
;; ============================================================================
DEF_FUNC ap_live_blocks
    push rbx
    sub rsp, 8
    extern tstate_list_lock
    extern tstate_list_head
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    mov rbx, [rel ap_exited_live]
    mov rax, [rel tstate_list_head]
.alb_loop:
    test rax, rax
    jz .alb_done
    add rbx, [rax + ThreadState.ts_alloc_live]
    mov rax, [rax + ThreadState.ts_next]
    jmp .alb_loop
.alb_done:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    mov rax, rbx
    add rsp, 8
    pop rbx
    leave
    ret
END_FUNC ap_live_blocks

;; ============================================================================
;; alloc_thread_flush() -> nothing
;;
;; Called by a worker thread during exit before tstate_unlink: drains all five
;; per-thread object freelists, then returns all cached local pool blocks and
;; unused bump-pointer tail blocks to ap_global_free under ap_global_lock.
;; ============================================================================
global alloc_thread_flush
DEF_FUNC alloc_thread_flush
    push rbx
    push r12
    push r13
    sub rsp, 8

    extern frame_pool_drain
    extern int_freelist_drain
    extern list_pool_drain
    extern slice_pool_drain
    extern tuple_pool_drain
    call frame_pool_drain
    call int_freelist_drain
    call list_pool_drain
    call slice_pool_drain
    call tuple_pool_drain

    lea rdi, [rel ap_global_lock]
    call rt_mutex_lock

    mov r12, [gs:ThreadState.ts_self]
    lea r13, [rel ap_global_free]
    xor ebx, ebx                            ; szidx = 0..AP_NCLASSES-1
.atf_class:
    cmp ebx, AP_NCLASSES
    jae .atf_done

    ; Move ts_sc_free[szidx] list to ap_global_free[szidx].
    mov rax, [r12 + ThreadState.ts_sc_free + rbx*8]
    test rax, rax
    jz .atf_bump
    mov rcx, rax
.atf_tail:
    mov rdx, [rcx]
    test rdx, rdx
    jz .atf_link
    mov rcx, rdx
    jmp .atf_tail
.atf_link:
    mov rdx, [r13 + rbx*8]
    mov [rcx], rdx
    mov [r13 + rbx*8], rax
    mov qword [r12 + ThreadState.ts_sc_free + rbx*8], 0
    mov dword [r12 + ThreadState.ts_sc_free_count + rbx*4], 0

.atf_bump:
    ; Carve remaining virgin blocks from [ts_sc_bump, ts_sc_bump_end) into
    ; ap_global_free[szidx] so short-lived threads never strand pool space.
    mov rax, [r12 + ThreadState.ts_sc_bump + rbx*8]
    mov rcx, [r12 + ThreadState.ts_sc_bump_end + rbx*8]
    lea rdx, [rel ap_class_size]
    mov edx, [rdx + rbx*4]                  ; blocksize
.atf_carve:
    lea rsi, [rax + rdx]
    cmp rsi, rcx
    ja .atf_bump_done
    mov r8, [r13 + rbx*8]
    mov [rax], r8
    mov [r13 + rbx*8], rax
    mov rax, rsi
    jmp .atf_carve
.atf_bump_done:
    mov qword [r12 + ThreadState.ts_sc_bump + rbx*8], 0
    mov qword [r12 + ThreadState.ts_sc_bump_end + rbx*8], 0

    inc ebx
    jmp .atf_class

.atf_done:
    lea rdi, [rel ap_global_lock]
    call rt_mutex_unlock
    add rsp, 8
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC alloc_thread_flush

;; ============================================================================
;; alloc_fork_prepare() -> nothing
;;
;; Acquire ap_global_lock before fork() so no detached thread mutates the
;; global free lists across the fork snapshot.
;; ============================================================================
global alloc_fork_prepare
DEF_FUNC_BARE alloc_fork_prepare
    lea rdi, [rel ap_global_lock]
    jmp rt_mutex_lock
END_FUNC alloc_fork_prepare

;; ============================================================================
;; alloc_fork_done() -> nothing
;;
;; Release ap_global_lock in the parent after fork().
;; ============================================================================
global alloc_fork_done
DEF_FUNC_BARE alloc_fork_done
    lea rdi, [rel ap_global_lock]
    jmp rt_mutex_unlock
END_FUNC alloc_fork_done

;; ============================================================================
;; alloc_reset_after_fork() -> nothing
;;
;; Reset allocator mutex in a forked child.
;; ============================================================================
global alloc_reset_after_fork
DEF_FUNC_BARE alloc_reset_after_fork
    mov dword [rel ap_global_lock], 0
    ret
END_FUNC alloc_reset_after_fork

;; ============================================================================
;; ap_realloc(rdi = ptr, rsi = size) -> rax = the resized block
;;
;; ap_realloc(NULL, n) is malloc(n), which src/compiler/ast.asm's Buf grower
;; relies on.  Never returns NULL, as ap_malloc does not.
;;
;; The old size is not passed and does not need to be: a pool never changes
;; class, so the block's size is a property of its address.  When the new size
;; still fits the block it already has -- every shrink, and every growth inside
;; one class -- this hands back the same pointer and copies nothing.
;; ============================================================================
DEF_FUNC_BARE ap_realloc
    extern tracemalloc_realloc
    cmp dword [rel tracemalloc_running], 0
    jne tracemalloc_realloc
END_FUNC ap_realloc

;; ap_realloc_raw(rdi = pointer, rsi = size) -> resized allocation, untraced
DEF_FUNC_BARE ap_realloc_raw
    test rdi, rdi
    jz .arl_as_malloc
%ifndef NO_POOL
    test rsi, rsi
    jnz .arl_sized
    mov esi, 1                              ; realloc(p, 0) must not answer NULL
.arl_sized:
    mov rax, rdi
    sub rax, [rel ap_span_base]
    cmp rax, [rel ap_span_len]
    jae .arl_libc                           ; a libc block stays a libc block:
                                            ; we cannot know how much to copy
    shr rax, AP_POOL_SHIFT
    lea rcx, [rel ap_pool_szidx]
    movzx ecx, byte [rcx + rax]
    lea rdx, [rel ap_class_size]
    mov ecx, [rdx + rcx*4]                  ; the block it already has
    cmp rsi, rcx
    jbe .arl_same

    push rbp
    mov rbp, rsp
    push rbx
    push r12                                ; 2 pushes, so the calls are aligned
    mov rbx, rdi                            ; the old block
    mov r12, rcx                            ; ...and its size
    mov rdi, rsi
    call ap_malloc_raw                      ; small -> a pool, large -> libc
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12                            ; the whole old BLOCK, so no min()
    extern ap_memcpy
    call ap_memcpy
    mov r12, rax
    mov rdi, rbx
    call ap_free_raw
    mov rax, r12
    pop r12
    pop rbx
    pop rbp
    ret

.arl_same:
    mov rax, rdi
    ret

.arl_libc:
%endif
    test rsi, rsi
    jnz .arl_libc_sized
    mov esi, 1
.arl_libc_sized:
    push rbp
    mov rbp, rsp
    push rdi
    push rsi
.arl_ask:
    call realloc wrt ..plt
    test rax, rax
    jz .arl_refused
    leave
    ret
.arl_as_malloc:
    mov rdi, rsi
    jmp ap_malloc_raw
.arl_refused:
    mov rdi, [rsp]
    call ap_more_memory
    mov rsi, [rsp]
    mov rdi, [rsp + 8]
    test eax, eax
    jnz .arl_ask
    lea rdi, [rel ap_oom_msg]
    call fatal_error        ; never returns
END_FUNC ap_realloc_raw

section .rodata
ap_oom_msg: db "Fatal: out of memory", 0

align 4
ap_class_size:
    dd   16,   32,   48,   64,   80,   96,  112,  128
    dd  144,  160,  176,  192,  208,  224,  240,  256
    dd  272,  288,  304,  320,  336,  352,  368,  384
    dd  400,  416,  432,  448,  464,  480,  496,  512
    dd  768, 1024, 1280, 1536, 1792, 2048


;; ============================================================================
;; The span, and the three words the fast paths read.
;;
;; Adjacent and first, because ap_free loads two of them on every call and one
;; cache line is one miss rather than two.
;; ============================================================================
section .data
align 64
ap_span_base:  dq 0         ; base of the pool-aligned span; 0 while there is none
ap_span_len:   dq 0         ; usable bytes; goes down in ap_span_give alone
ap_pool_next:  dq 0         ; the next pool to carve
ap_pool_end:   dq 0         ; span_base + span_len
ap_table_base:     dq 0     ; the collector's region, and its size
ap_table_size:     dq 0
ap_table_busy:     dq 0     ; some table is in it
ap_reserve_pieces: dq 0     ; how many entries of ap_reserve are mapped
ap_state:      dd AP_UNINIT

align 8
ap_span_ladder:
    dq AP_SPAN_TRY_0
    dq AP_SPAN_TRY_1
    dq AP_SPAN_TRY_2

section .bss
global ap_force_libc_malloc
ap_force_libc_malloc: resb 1
alignb 8
alignb 64
; Global allocator lock (32-bit futex) guarding span creation, pool carving,
; and ap_global_free batch spill/refill.
ap_global_lock:  resd 1
                 resb 60
; Global overflow free lists per size class (filled by AP_BATCH spills and
; exiting thread flushes).
ap_global_free:  resq AP_NCLASSES
ap_reserve:      resq AP_PIECES_MAX     ; what ap_more_memory gives up
alignb 64
; Residual live-block delta folded in by exited threads under tstate_list_lock.
global ap_exited_live
ap_exited_live:  resq 1

;; One byte per pool saying which size class it was carved for.  Demand-zero,
;; and only the pages for pools that actually exist are ever touched -- they
;; are dense, because pools are carved in address order.
alignb 64
ap_pool_szidx:   resb AP_NPOOLS_MAX
