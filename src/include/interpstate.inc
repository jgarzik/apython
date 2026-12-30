; interpstate.inc - the one interpreter state, reached through gs
;
; ThreadState (threadstate.inc) is per-thread execution state.  InterpState
; is per-interpreter: everything mutable that belongs to one interpreter
; rather than to the process.  A thread reaches it through
; ThreadState.interp; a subinterpreter's thread installs its own
; ThreadState pointing at its own InterpState.
;
; Process-global (stays a [rel global]): allocator, pool, GC generations,
; opcode tables, v_f64_off, pathconfig buffers, C-library state.
; Rule: mutable and interpreter-owned -> field here; read-only or a
; process resource -> global.

%ifndef INTERPSTATE_INC
%define INTERPSTATE_INC

%include "threadstate.inc"

struc InterpState
    .id:            resq 1  ; unique, never reused; main is 0
    .lock:          resb 48 ; leaf lock: interpreter lifecycle only
    .flags:         resq 1  ; ISF_* below
    .sys_modules:   resq 1  ; dict: this interpreter's sys.modules
    .sys_module:    resq 1  ; PyModuleObject*: this interpreter's sys module
    .builtins:      resq 1  ; builtins module object
    .builtin_cache: resq 1  ; per-interpreter core builtin cache (sys, builtins)
    .main_mod:      resq 1  ; __main__ module object
    .globals:       resq 1  ; borrowed __main__.__dict__ (persistent across jobs)
    .import_time_level: resq 1
    .import_time_accum: resq 1
    .intern_lock:   resb 48
    .intern_slots:  resq 1  ; intern table
    .intern_cap:    resq 1
    .intern_used:   resq 1
    .type_cache:    resq 1  ; per-interpreter type versions
    .dunder_lock:   resb 48
    .dunder_keys:   resq 1
    .dunder_vals:   resq 1
    .gc_roots:      resq 1  ; GC root list for this interpreter
    .audit_lock:    resb 48
    .audit_hooks:   resq 1
    .audit_cap:     resq 1
    .audit_count:   resq 1
    .handles:       resq 1  ; per-interpreter module handle tables
    .config:        resq 1  ; PyConfig-shaped dict
    .thread:        resq 1  ; pthread_t of the interpreter's thread
    .tstate_init:   resq 1  ; pre-allocated ThreadState* for worker startup
    .join_lock:     resb 48 ; lifecycle lock for run/destroy handshake
    .join_cond:     resb 64 ; pthread_cond_t for run/destroy handshake
    .job:           resq 1  ; pending run job (code str), or 0
    .job_done:      resd 1  ; 1 when the job finished
    .running:       resd 1  ; 1 while a run_string job is active
    .job_exc:       resq 1  ; exception Value from the job, or 0
    .job_shared:    resq 1  ; shared XID list for the pending job, or 0
    .ready:         resd 1  ; 1 once worker startup finished, -1 on error
    .shutdown:      resd 1  ; 1: interpreter thread exits after current job
    .thread_running: resd 1 ; 1 while worker pthread exists and is unjoined
    .pad_tail:      resd 1
    .thread_count:  resq 1  ; live _thread.start_new_thread workers in this interp
    .id_refcount:   resq 1  ; live InterpreterID objects referencing this interp
    .requires_idref: resd 1 ; 1: destroy when id_refcount drops to 0
    .imp_lock_word: resd 1  ; per-interpreter import lock futex
    .imp_lock_owner: resq 1 ; owner ThreadState* or 0
    .imp_lock_level: resq 1 ; reentrant recursion depth
    .recursion_limit: resq 1 ; sys.getrecursionlimit() (default 1000)
    .int_max_str_digits: resq 1 ; sys.get_int_max_str_digits() (default 4300)
    .atfork_before: resq 1  ; os.register_at_fork before list (or 0)
    .atfork_parent: resq 1  ; os.register_at_fork after_in_parent list (or 0)
    .atfork_child:  resq 1  ; os.register_at_fork after_in_child list (or 0)
    .subclass_lock: resd 1  ; per-interpreter __subclasses__ lock
    .subclass_pad:  resd 1
    .subclass_table: resq 1 ; per-interpreter base_addr -> SubList dict
    .subclass_live: resq 1  ; per-interpreter subclass_table size
    .pk_state:      resq 1  ; per-interpreter _pickle state array (PKS_COUNT*8)
    .codec_encode:  resq 1  ; per-interpreter _codecs._encode_text
    .codec_decode:  resq 1  ; per-interpreter _codecs._decode_text
    .codec_surr:    resq 1  ; per-interpreter _codecs._encode_surrogates
    .codec_devval:  resq 1  ; per-interpreter _codecs._dev_validate
    .union_type_alias: resq 1 ; per-interpreter _typing.TypeAliasType
    .tm_strptime:   resq 1  ; per-interpreter _strptime._strptime_time
    .et_comment_fac: resq 1 ; per-interpreter _elementtree Comment factory
    .et_pi_fac:     resq 1  ; per-interpreter _elementtree PI factory
    .wm_last_filters: resq 1 ; per-interpreter cached warnings.filters
    .sigmask:       resb 128 ; parent sigmask inherited by worker thread
endstruc

ISF_ISOLATED       equ 1
ISF_GIL_DISABLED   equ 2

; Load a field of the current interpreter into %1.
%macro INTERP_GET 2
    mov %1, [gs:ThreadState.interp]
    mov %1, [%1 + InterpState.%2]
%endmacro

; Load the current interpreter's builtins.__dict__ into %1 (falls back to
; builtins_dict_global before InterpState.builtins is installed at startup).
%macro INTERP_GET_BUILTINS_DICT 1
    mov %1, [gs:ThreadState.interp]
    mov %1, [%1 + InterpState.builtins]
    test %1, %1
    jz %%fb
    mov %1, [%1 + PyModuleObject.mod_dict]
    jmp %%done
%%fb:
    extern builtins_dict_global
    mov %1, [rel builtins_dict_global]
%%done:
%endmacro

; Store %2 into a field of the current interpreter, through scratch %3.
%macro INTERP_SET 3
    mov %3, [gs:ThreadState.interp]
    mov [%3 + InterpState.%1], %2
%endmacro

; Increment a qword field of the current interpreter, through scratch %2.
%macro INTERP_INC 2
    mov %2, [gs:ThreadState.interp]
    inc qword [%2 + InterpState.%1]
%endmacro

; Gated futex lock on a resd field of the current interpreter.
%macro INTERP_LOCK 1
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    je %%skip
    push rdi
    mov rdi, [gs:ThreadState.interp]
    lea rdi, [rdi + InterpState.%1]
    extern rt_mutex_lock_p
    call rt_mutex_lock_p
    pop rdi
%%skip:
%endmacro

%macro INTERP_UNLOCK 1
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    je %%skip
    push rdi
    mov rdi, [gs:ThreadState.interp]
    lea rdi, [rdi + InterpState.%1]
    extern rt_mutex_unlock_p
    call rt_mutex_unlock_p
    pop rdi
%%skip:
%endmacro

%endif ; INTERPSTATE_INC
