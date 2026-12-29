; threadstate.inc - the per-thread interpreter state, reached through gs
;
; Everything the interpreter keeps that belongs to ONE thread of execution
; rather than to the process: the exception in flight and the one being
; handled, the dispatch loop's published registers, the "pending" words one
; call site leaves for the next, the recursion counters, the frame data
; stack, the repr and traceback cycle guards, the trace hooks and the asyncio
; event loop with its backend.  Process-wide state (protected by leaf locks
; or atomics) -- the allocator, freelists, the collector's generations, type
; and inline caches, interned strings, weakref and signal tables -- stays an
; ordinary global.
;
; The block is addressed through the gs segment base, which main sets with
; arch_prctl(ARCH_SET_GS) before anything reads a field (tstate_install in
; src/eval.asm).  glibc owns fs; gs is free on x86-64 Linux.  So a field is
;
;     mov rax, [gs:ThreadState.current_exception]
;
; which costs what `mov rax, [rel current_exception]` did.  A field whose
; ADDRESS is wanted is reached through ts_self, the block's own linear
; address:
;
;     mov rax, [gs:ThreadState.ts_self]
;     lea rax, [rax + ThreadState.tb_seen]
;
; and an array field can be indexed in place: [gs:ThreadState.tb_seen + rdx*8].
;
; Field order is layout: the first cache line is the words eval_frame and
; eval_return touch, and the byte flags go last so nothing after
; them is off 8-byte alignment.

%ifndef THREADSTATE_INC
%define THREADSTATE_INC

; tb_print_one's cycle guard: how many exceptions one report remembers.
TB_SEEN_MAX equ 64

; Per-thread lazy path scratch layout (allocated via ts_get_path_scratch,
; freed on worker thread exit).
TS_PATH_IMPORT equ 0            ; 4096B: import_path_buf
TS_PATH_ISP    equ 4096         ; 4096B: import_source_path buffer
TS_PATH_IAP    equ 8192         ; 4096B: import_abs_path buffer
TS_PATH_PYCW   equ 12288        ; 4160B: pycw_path
TS_PATH_PYTMP  equ 16448        ; 4160B: pycw_tmp
TS_PATH_SIZE   equ 20608

TS_ERRBUF_SIZE equ 512
TS_NUMBUF_SIZE equ 32

TUPLE_POOL_SIZES equ 19         ; the longest tuple a free list keeps

; ThreadState.systrace_any: what eval_frame has to see to on entry and exit.
SYSTRACE_ANY_HOOK equ 1         ; sys.settrace or sys.setprofile is in use
SYSTRACE_ANY_PERF equ 2         ; perf trampolines are on, for every thread

struc ThreadState
    ; ---- line 0: the dispatch loop's words --------------------------------
    .current_exception:   resq 1  ; PyExceptionObject* or NULL -- IN FLIGHT
    .handled_exception:   resq 1  ; PyExceptionObject* or NULL -- BEING HANDLED
    .eval_base_rsp:       resq 1  ; machine rsp at eval dispatch level
    .eval_saved_r12:      resq 1  ; the running frame, set at frame entry; the
                                  ; IP and stack top are published in it
                                  ; by PUBLISH_FRAME (disp_ip / disp_sp)
    .eval_co_names:       resq 1  ; &co_names.ob_item[0]
    .eval_co_consts:      resq 1  ; &co_consts.ob_item[0]
    .kw_names_pending:    resq 1  ; kw names tuple for the next CALL, or NULL
    .recursion_depth:     resq 1  ; Python call depth
    ; ---- line 1 -----------------------------------------------------------
    .c_recursion_depth:   resq 1  ; C-level container recursion depth
    .frame_datastack_top: resq 1  ; frame data stack: next free byte
    .frame_datastack_end: resq 1  ;   one past the current chunk
    .frame_datastack_base: resq 1 ;   the current chunk
    .attr_error_pending:  resq 1  ; AttributeError __getattr__ handed back
    .ts_self:             resq 1  ; this block's own linear address
    .eval_stack_floor:    resq 1  ; lowest safe rsp at Python frame entry
    .ts_eval_breaker:     resq 1  ; per-thread breaker bits (EB_BRC_MERGE, EB_GC_COLLECT)
    ; ---- the rest ---------------------------------------------------------
    .ts_reserve_polls:    resq 1  ; counts for ap_reserve_poll
    .class_kwnames_pending: resq 1  ; class keywords for __init_subclass__
    .class_kwvalues_pending: resq 1
    .class_metatype_pending: resq 1 ; the metatype type.__new__ was handed
    .instance_getattr_skip: resq 1  ; object object.__getattribute__ resolves
    .trash_nesting:       resq 1  ; dealloc nesting (trashcan)
    .trash_buf:           resq 1  ;   libc-realloc'd PyObject** deferred stack
    .trash_len:           resq 1  ;   entries currently deferred
    .trash_cap:           resq 1  ;   allocated capacity of trash_buf
    .repr_depth:          resq 1  ; container repr recursion guard: depth
    .repr_stack:          resq 1  ;   the entries, on the heap
    .repr_stack_cap:      resq 1  ;   their capacity
    .tracing_depth:       resq 1  ; non-zero inside a trace/profile callback
    .sys_tracefunc:       resq 1  ; sys.settrace function, Value or 0
    .sys_profilefunc:     resq 1  ; sys.setprofile function, Value or 0
    .systrace_any:        resq 1  ; SYSTRACE_ANY_* bits, changed atomically
    .ts_trace_event:      resq 1  ; active trace event: 1=call,2=line,3=return,4=exc,5=op
    .ts_trace_frame:      resq 1  ; PyFrame* currently being traced by systrace_invoke
    .ts_trace_flocals:    resq 1  ; non-zero if trace callback accessed frame.f_locals
    .ts_jump_exc_dirty:   resq 1  ; non-zero if f_lineno unwound an except block
    .ts_jump_new_exc:     resq 1  ; new handled_exception (owned or 0) to install in eval_hook_thunk
    .ts_jump_pending:     resq 1  ; non-zero if f_lineno updated disp_ip for eval_hook_thunk
    .mon_is_reraise:      resq 1  ; non-zero when eval_exception_unwind came from RERAISE/bare raise
    .coroutine_origin_depth: resq 1
    .asyncgen_firstiter_hook: resq 1
    .asyncgen_finalizer_hook: resq 1
    .gc_collect_rsp:      resq 1  ; rsp of the collection THIS thread runs
    .ts_marshal:          resq 1  ; lazy MarshalState* (src/include/marshal.inc)
    .ts_eventloop:        resq 1  ; lazy EventLoopState* (src/include/eventloop.inc)
    .ts_next:             resq 1  ; the list of every thread's state, which
    .ts_prev:             resq 1  ;   tstate_list_head anchors (src/attach.asm)
    .ts_ident:            resq 1  ; pthread_self(), what get_ident() answers
    .ts_native_id:        resq 1  ; gettid()
    .ts_fault_slot:        resq 1  ; process-lifetime diagnostic stack buffers
    .ts_fault_frame:       resq 1  ; most recently published frame and code
    .ts_fault_code:        resq 1
    .ts_fault_line:        resq 1
    .ts_fault_ip_start:    resq 1
    .ts_fault_ip_end:      resq 1
    .ts_fault_budget:      resq 1  ; dispatches until the next sampled snapshot
    .ts_altstack:          resq 1  ; mmap'd 64 KiB alternate signal stack base
    .ts_tid:              resd 1  ; compact recycled owner ID (main=1; 0=immortal)
    .ts_mutex_init:       resd 1  ; 0=biased, OBJ_MUTEX_INFLATED=pre-inflated (pairs with ts_tid)
    .ts_state:            resd 1  ; TS_STATE_ATTACHED / DETACHED / PARKED
    .ts_revoke_count:     resd 1  ; biased-lock revocations on objects owned by this thread
    .ts_bias_match:       resq 1  ; zero-extended ts_tid (or -1 if biased locking disabled)
    .ts_biased_objs:      resq 4  ; up to 4 active owner-biased OBJ_LOCK PyObject* slots
    .ts_dict_ver:         resq 1  ; thread-local dict version cursor (4096-block from dict_version_clock)
    .ts_brc_hash_next:    resq 1  ; next ThreadState* in brc_buckets[tid & 63]
    .ts_brc_buf:          resq 1  ; libc-malloc'd PyObject** BRC merge queue
    .ts_brc_len:          resq 1  ; queued object count in ts_brc_buf
    .ts_brc_cap:          resq 1  ; capacity of ts_brc_buf
    .ts_locks_held:       resq 1  ; Python locks acquired less those this thread
                                  ;   released (see brc_locks_held)
    .ts_const_tick:       resd 1  ; remote constant loads, for RCF_CONST sampling
                          resd 1
    .ts_qsbr_buf:         resq 1  ; libc-malloc'd PyObject** deferred IC retire batch
    .ts_qsbr_len:         resq 1  ; retired object count in ts_qsbr_buf
    .ts_dict:             resq 1  ; this thread's own dict, or NULL: where
                                  ;   _thread._local keeps its namespaces
    .ts_context:          resq 1  ; the current contextvars.Context, owned, or NULL
    .ts_context_ver:      resq 1  ; changes whenever what it maps may have
    .ts_dec_context:      resq 1  ; decimal's current context, borrowed from
                                  ;   .ts_context, or NULL
    .ts_dec_context_ver:  resq 1  ; what .ts_context_ver was when it was read
    .import_path_override: resq 1 ; search path for one import, or NULL
    .comp_inherit_future: resq 1  ; PEP 563 inherited by the next compile
    .comp_optimize_override: resq 1 ; 0 = use SF_OPTIMIZE; 1/2/3 = optimize 0/1/2
    .tb_seen_n:           resq 1  ; traceback printing: cycle guard count
    .tb_chain_suppress:   resq 1  ;   print no __cause__/__context__ chain
    .tb_output_sink:      resq 1  ;   redirected stream for a contextual report
    .tb_seen:             resq TB_SEEN_MAX  ; the exceptions already printed
    .asyncio_running_loop: resq 1 ; owned stdlib loop Value, or zero
    ; ---- module per-thread state (ctypes, ssl) ----------------------------
    .cx_errno:            resq 1  ; ctypes use_errno=True private errno
    .ssl_last_errno:      resq 1  ; _sslcore last engine errno
    .ssl_pw_len_plus1:    resq 1  ; _sslcore PEM password len+1 (0 = none)
    .ssl_pw_buf:          resq 1  ; _sslcore lazily malloc'd 1024B pw buffer
    ; ---- per-thread scratch & reentrant subsystem channels ----------------
    .ts_sre_cpcache:      resq 4  ; SRE_CpCache: buf, len, subject, borrows
    .ts_path_scratch:     resq 1  ; lazy malloc'd TS_PATH_SIZE bytes
    .ts_import_ns_portions: resq 1 ; PEP 420 portion list for current search
    .ts_fs_printf_pending: resq 1 ; format.asm % vs format() channel
    .ts_io_readinto_msg:  resq 1  ; io.asm readinto vs readinto1 error msg
    .ts_gm_referents_out: resq 1  ; modules/gc.asm get_referents target list
    .ts_udn_active:       resq 1  ; unicodenorm active UdnTables*
    .ts_udn_pending_tables: resq 1 ; unicodenorm pending UdnTables*
    .ts_errbuf:           resb TS_ERRBUF_SIZE ; primary error/format scratch
    .ts_errname:          resq 1  ; borrowed str a compiler message names, for
                                  ; the 0xff in ts_errbuf to stand for
    .ts_err_dyn:          resq 1  ; growable per-thread C-string error buffer (libc)
    .ts_err_dyn_cap:      resq 1  ; byte capacity of ts_err_dyn
    .ts_numbuf:           resb TS_NUMBUF_SIZE ; integer formatting scratch
    ; ---- per-thread pool allocator cache & object freelists ----------------
    .ts_sc_free:          resq 38 ; AP_NCLASSES per-thread free-list heads
    .ts_sc_free_count:    resd 38 ; per-class local free-list lengths
    .ts_sc_bump:          resq 38 ; per-class current pool bump ptr
    .ts_sc_bump_end:      resq 38 ; per-class current pool end ptr
    .ts_alloc_live:       resq 1  ; signed net live blocks for this thread
    .ts_tracemalloc_pause: resq 1 ; suppress tracing while building diagnostic results
    .ts_frame_pool:       resq 8  ; 4 x (head:8, count:4, pad:4)
    .ts_int_freelist:     resq 1  ; PyIntObject freelist head
    .ts_int_freelist_cnt: resq 1  ; PyIntObject freelist count
    .ts_list_pool_head:   resq 1  ; PyListObject freelist head
    .ts_list_pool_count:  resd 1  ; PyListObject freelist count
    .ts_list_pool_pad:    resd 1
    .ts_slice_pool_head:  resq 1  ; PySliceObject freelist head
    .ts_slice_pool_count: resd 1  ; PySliceObject freelist count
    .ts_slice_pool_pad:   resd 1
    .ts_tuple_pool:       resq 2 * TUPLE_POOL_SIZES ; (head:8, count:4, pad:4) for each length from 1
    .ts_gen0:             resq 2  ; private PyGC_Head sentinel for this thread's gen0 (GC_TAG_LOCAL=7)
    .ts_gen0_count:       resq 1  ; this thread's gen0 allocation count (lock-free)
    .tb_unwind_ip:        resq 1  ; RERAISE oparg!=0: real IP for exception table lookup
    .tb_eg_depth:         resq 1  ; exception-group nesting of the report being printed
    .tb_eg_close:         resq 1  ; the group being printed still owes its closing rule
    ; ---- byte flags, last -------------------------------------------------
    .throw_pending:       resb 1  ; gen_throw set current_exception
    .tb_suppress_frame:   resb 1  ; the next unwind adds no traceback entry
    .ts_ic_pad:           resw 1
    .ts_ic_active:        resd 1  ; 1 while in asymmetric-RCU IC read section
    ; ---- per-thread sharded refcount deltas (indexed by ob_ref_local) -----
    .ts_sharded_rc:       resd 1024 ; SHARDED_RC_CAP signed int32 deltas
    .interp:              resq 1  ; InterpState* (interpstate.inc)
endstruc

%endif ; THREADSTATE_INC
