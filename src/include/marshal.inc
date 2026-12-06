; marshal.inc - Per-thread marshal reader/writer state (lazily allocated)

%ifndef MARSHAL_INC
%define MARSHAL_INC

struc MarshalState
    ; ---- unmarshal reader (src/marshal.asm) --------------------------------
    .marshal_buf:       resq 1  ; the bytes being read
    .marshal_pos:       resq 1  ;   the read position
    .marshal_len:       resq 1  ;   their length
    .marshal_refs:      resq 1  ; FLAG_REF table: PyObject*[]
    .marshal_ref_count: resq 1  ;   entries in use
    .marshal_ref_cap:   resq 1  ;   capacity
    .marshal_soft:      resq 1  ; refuse softly rather than fatally
    .marshal_error:     resq 1  ; MARSHAL_ERR_*, the first refusal recorded
    .marshal_rsp_floor: resq 1  ; how far down the machine stack it may nest
    .marshal_read:      resq 1  ; bound file.read for incremental marshal.load
    .marshal_readinto:  resq 1  ; bound file.readinto for incremental marshal.load
    .marshal_tmpbuf:    resq 1  ; scratch buffer for streaming marshal_read_bytes
    .marshal_tmpcap:    resq 1  ; capacity of marshal_tmpbuf
    ; ---- marshal writer (src/marshalw.asm) ---------------------------------
    .ts_mw_buf:         resq 1  ; output byte buffer
    .ts_mw_len:         resq 1  ; bytes written
    .ts_mw_cap:         resq 1  ; buffer capacity
    .ts_mw_error:       resq 1  ; first refusal recorded
    .ts_mw_memo:        resq 1  ; {ptr, index} pairs
    .ts_mw_memo_len:    resq 1
    .ts_mw_memo_cap:    resq 1
    .ts_mw_version:     resq 1  ; format version (0..4)
    .ts_mw_depth:       resq 1  ; recursion depth
    .ts_pycw_dirlen:    resq 1  ; pyc_cache_path dirlen out
    .ts_pycw_len:       resq 1  ; pyc_cache_path len out
endstruc

; Ensure gs:ThreadState.ts_marshal is allocated; preserves rdi..r9, sets r11.
%macro ENSURE_MARSHAL 0
    mov r11, [gs:ThreadState.ts_marshal]
    test r11, r11
    jnz %%have_ms
    extern marshal_alloc_state
    call marshal_alloc_state
    mov r11, rax
%%have_ms:
%endmacro

%endif ; MARSHAL_INC
