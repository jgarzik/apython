; frameobj.asm - the frame object, which is a VIEW onto a live frame.
;
; A PyFrame is pooled and recycled: eval_frame takes one from a free list and
; puts it back on return, so a frame object cannot simply BE the frame the way
; CPython's is.  What it can do is point at one and know when to stop.
;
; PyFrame.frame_obj holds the view, borrowed; PyFrameObject.f_frame holds the
; frame, borrowed.  frameobj_for hands back the one that already exists rather
; than making a second, which is what lets sys._getframe() answer the same
; object twice and lets a trace function write f_trace onto a frame it will be
; handed again later -- bdb compares frames by IDENTITY across events, and a
; fresh copy per event makes every one of those comparisons false.
;
; frameobj_detach is CPython's take_ownership: frame_free calls it just before
; the pool reclaims the frame, and it copies out everything that will stop
; being readable -- the line, the instruction offset, the fast locals -- and
; drops both pointers.  After detachment the object holds a self-contained
; snapshot and every attribute remains readable.
;
; A traceback entry's frame object (frameobj_from_code) is born detached: by
; the time anything looks at a traceback the frame is long gone.
;
; Between them that covers what the stdlib does with a frame -- warnings.warn
; reads f_globals to find the module a warning came from and walks f_back to
; skip its own frames -- and what a debugger does, which is everything else.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "opcodes.inc"

extern dict_get
extern dict_set
extern dict_set_str
extern dict_del_opt
extern ap_malloc
extern ap_free
extern cell_type
extern obj_decref
extern type_type
extern dict_new
extern frame_fast_to_locals
extern str_from_cstr_heap
extern str_data_cmp
extern bool_true
extern bool_false
extern exc_ValueError_type
extern exc_TypeError_type
extern exc_AttributeError_type
extern rbt_append_cstr
extern dict_type
extern obj_as_index

;; FRAMEOBJ_DROP field -- release one owned field during dealloc.
%macro FRAMEOBJ_DROP 1
    mov rdi, [rbx + PyFrameObject.%1]
    test rdi, rdi
    jz %%skip
    mov qword [rbx + PyFrameObject.%1], 0
    call obj_decref
%%skip:
%endmacro

;; FRAMEOBJ_ATTR name, field -- one object-valued attribute of the snapshot.
%macro FRAMEOBJ_ATTR 2
    mov rdi, [rbp - FOG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, %1
    call str_data_cmp
    test eax, eax
    jnz %%next
    mov rax, [rbp - FOG_SELF]
    mov rax, [rax + PyFrameObject.%2]
    test rax, rax
    jz %%none
    INCREF_V rax, rcx           ; f_trace holds whatever was assigned
    jmp %%have
%%none:
    LOAD_NONE rax               ; which increfs; a second one here leaked it
%%have:
    leave
    ret
%%next:
%endmacro

;; FRAMEOBJ_FLAG name, field -- one of the two trace flags.  They are stored
;; as plain 0/1 words rather than as objects, so FRAMEOBJ_ATTR is wrong for
;; them: its INCREF would write through the number.
%macro FRAMEOBJ_FLAG 2
    mov rdi, [rbp - FOG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, %1
    call str_data_cmp
    test eax, eax
    jnz %%next
    mov rax, [rbp - FOG_SELF]
    cmp qword [rax + PyFrameObject.%2], 0
    je %%false
    lea rax, [rel bool_true]
    jmp %%have
%%false:
    lea rax, [rel bool_false]
%%have:
    INCREF rax
    leave
    ret
%%next:
%endmacro

section .text

;; ============================================================================
;; frameobj_new(rdi = a live PyFrame*) -> rax = the view, or 0
;;
;; The one reference it comes back with is the FRAME's, parked in
;; PyFrame.frame_obj; go through frameobj_for, which is what hands out a
;; reference of your own.  f_back is filled in by the caller, which walks the
;; chain outward.
;; ============================================================================
FON_FRAME_IN equ 8
FON_OBJ      equ 16
FON_FRAME    equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL frameobj_new, FON_FRAME
    push rbx
    mov [rbp - FON_FRAME_IN], rdi

    ; Through the collector, not ap_malloc.  A frame object can be part of a
    ; cycle it is the only route into: `f = sys._getframe()` puts the object
    ; in the very f_locals that frameobj_detach then copies the fast locals
    ; into, so the object refers to itself and its refcount never reaches
    ; zero.  The type has had tp_traverse and tp_clear all along and the
    ; collector never saw one, because nothing tracked it -- so every such
    ; frame, its locals dict, and every local in it leaked.
    mov edi, PyFrameObject_size
    lea rsi, [rel frame_object_type]
    extern gc_alloc
    call gc_alloc               ; sets ob_ref_local = 1, ob_tid, and ob_type
    test rax, rax
    jz .fon_fail
    mov rbx, rax
    mov qword [rbx + PyFrameObject.f_back], 0
    mov qword [rbx + PyFrameObject.f_trace], 0
    mov qword [rbx + PyFrameObject.f_trace_lines], 1
    mov qword [rbx + PyFrameObject.f_trace_opcodes], 0
    mov qword [rbx + PyFrameObject.f_lineno], 0
    mov qword [rbx + PyFrameObject.f_lasti], 0
    mov qword [rbx + PyFrameObject.ft_line], -1
    mov qword [rbx + PyFrameObject.ft_prev], -1
    mov qword [rbx + PyFrameObject.f_fast], 0
    mov qword [rbx + PyFrameObject.f_nfast], 0
    ; The view is live from here: the frame keeps a borrowed pointer back, and
    ; frameobj_for finds it rather than building a second object.
    mov rdi, [rbp - FON_FRAME_IN]
    mov [rbx + PyFrameObject.f_frame], rdi
    mov [rdi + PyFrame.frame_obj], rbx

    mov rax, [rdi + PyFrame.code]
    mov [rbx + PyFrameObject.f_code], rax
    test rax, rax
    jz .fon_no_code
    INCREF rax
.fon_no_code:

    mov rdi, [rbp - FON_FRAME_IN]
    mov rax, [rdi + PyFrame.globals]
    test rax, rax
    jnz .fon_have_globals
    LOAD_NONE rax
.fon_have_globals:
    mov [rbx + PyFrameObject.f_globals], rax
    INCREF rax

    mov rdi, [rbp - FON_FRAME_IN]
    mov rax, [rdi + PyFrame.locals]
    test rax, rax
    jnz .fon_have_locals
    ; A frame using fast locals has no dict; CPython builds one on demand and
    ; this hands back the globals, which is what locals() does at module
    ; scope and the closest honest answer here.
    mov rax, [rbx + PyFrameObject.f_globals]
.fon_have_locals:
    mov [rbx + PyFrameObject.f_locals], rax
    INCREF rax

    mov rdi, [rbp - FON_FRAME_IN]
    mov rax, [rdi + PyFrame.builtins]
    test rax, rax
    jnz .fon_have_builtins
    LOAD_NONE rax
.fon_have_builtins:
    mov [rbx + PyFrameObject.f_builtins], rax
    INCREF_V rax, rcx

    ; No position yet: f_lineno and f_lasti are read through
    ; frameobj_refresh_pos, which asks the live frame.  logging.findCaller
    ; makes a view of every frame it walks, and decoding a line table for
    ; each was a third of logging.info().

    ; Tracked last: every field it traverses is filled by now, and gc_track
    ; can collect.
    mov rdi, rbx
    extern gc_track
    call gc_track

    mov rax, rbx
    pop rbx
    leave
    ret
.fon_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC frameobj_new

;; ============================================================================
;; frameobj_refresh_pos(rdi = a PyFrameObject*) -> nothing (f_lineno and
;;   f_lasti updated in place)
;;
;; Recompute f_lineno and f_lasti from where the live frame is NOW.  A
;; detached view keeps what it was left with; that is the whole point of
;; detaching.  frameobj_detach leaves only f_lasti and marks f_lineno
;; FO_LINENO_LAZY; the line is decoded from f_lasti here, once, if anyone asks.
;;
;; Every frame's position is its PyFrame.disp_ip, which DISPATCH writes on
;; each instruction: the innermost frame's is the instruction running, an
;; outer one's is the call it is waiting in.  A frame that has never run has
;; 0 there and is answered from instr_ptr.  Reading only instr_ptr answered 0
;; for every running frame.
;; ============================================================================
global frameobj_refresh_pos
DEF_FUNC frameobj_refresh_pos, 8            ; 1 push, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    mov rcx, [rbx + PyFrameObject.f_frame]
    test rcx, rcx
    jz .frp_detached
    ; Nothing is written unless there is a real answer.  A frame that has run
    ; to completion has no IP left to read, and zeroing first meant that the
    ; refresh frameobj_detach makes on the way out threw away the last
    ; position the frame WAS at -- so f_lineno went to 0 exactly when the
    ; object stopped being able to recompute it.
    mov rdi, [rbx + PyFrameObject.f_code]
    test rdi, rdi
    jz .frp_done
    mov rsi, [rcx + PyFrame.disp_ip]
    test rsi, rsi
    jnz .frp_have_ip
    mov rsi, [rcx + PyFrame.instr_ptr]
.frp_have_ip:
    test rsi, rsi
    jz .frp_no_ip
    lea rax, [rdi + PyCodeObject.co_code]
    sub rsi, rax                ; the byte offset
    js .frp_no_ip
    ; f_lasti is a BYTE offset into co_code, as CPython's is; the line table
    ; is indexed in code units, so the two are kept apart here.
    mov [rbx + PyFrameObject.f_lasti], rsi
    shr rsi, 1                  ; code units are two bytes
.frp_line:
    push rsi
    sub rsp, 8
    extern code_addr2line_strict
    call code_addr2line_strict
    add rsp, 8
    pop rsi
    cmp eax, -1
    jne .frp_store_ln
    ; Function/generator/closure entry fires 'call' before prologue opcodes
    ; (MAKE_CELL, COPY_FREE_VARS, RETURN_GENERATOR, POP_TOP) reach RESUME 0.
    ; Scan forward across prologue opcodes to RESUME so 'call' sees RESUME's
    ; line (co_firstlineno) while genuine NO_LOCATION instructions still yield None.
    mov rdi, [rbx + PyFrameObject.f_code]
    mov edx, [rdi + PyCodeObject.co_code_len]
    shr edx, 1                  ; code units
.frp_prolog_scan:
    cmp rsi, rdx
    jae .frp_noline
    movzx eax, byte [rdi + PyCodeObject.co_code + rsi*2]
    cmp eax, OP_RESUME
    je .frp_prolog_resume
    cmp eax, OP_MAKE_CELL
    je .frp_prolog_next
    cmp eax, OP_COPY_FREE_VARS
    je .frp_prolog_next
    cmp eax, OP_RETURN_GENERATOR
    je .frp_prolog_next
    cmp eax, OP_POP_TOP
    je .frp_prolog_next
    jmp .frp_noline
.frp_prolog_next:
    inc rsi
    jmp .frp_prolog_scan
.frp_prolog_resume:
    call code_addr2line_strict
    cmp eax, -1
    jne .frp_store_ln
.frp_noline:
    ; An explicit NO_LOCATION entry in co_linetable yields f_lineno == None
    ; (encoded as -1), matching PEP 626 and CPython 3.12's PyFrame_GetLineNumber.
    mov qword [rbx + PyFrameObject.f_lineno], -1
    jmp .frp_done
.frp_no_ip:
    cmp qword [rbx + PyFrameObject.f_lineno], 0
    jne .frp_done
    mov rdi, [rbx + PyFrameObject.f_code]
    mov eax, [rdi + PyCodeObject.co_firstlineno]
.frp_store_ln:
    movsxd rax, eax
    mov [rbx + PyFrameObject.f_lineno], rax
.frp_done:
    pop rbx
    leave
    ret
.frp_detached:
    ; What it holds is what it gets -- unless that is the lazy mark detach
    ; left, which says "the line of f_lasti, not yet decoded".
    mov rax, FO_LINENO_LAZY
    cmp [rbx + PyFrameObject.f_lineno], rax
    jne .frp_done
    mov rdi, [rbx + PyFrameObject.f_code]
    mov rsi, [rbx + PyFrameObject.f_lasti]
    shr rsi, 1
    jmp .frp_line
END_FUNC frameobj_refresh_pos

;; ============================================================================
;; frameobj_capture_pos(rdi = a PyFrameObject*) -> nothing
;;
;; What frameobj_detach needs: f_lasti from the live frame, which costs a
;; subtraction, and f_lineno marked FO_LINENO_LAZY so frameobj_refresh_pos
;; decodes it on demand.  Most views die unread -- every frame
;; logging.findCaller walks -- and decoding each one's line table on the way
;; out was most of what detaching cost.  A frame with no IP to read takes the
;; full refresh, which answers it from what the view already holds.
;; ============================================================================
DEF_FUNC_LOCAL frameobj_capture_pos
    mov rcx, [rdi + PyFrameObject.f_frame]
    test rcx, rcx
    jz .fcp_full
    mov rax, [rdi + PyFrameObject.f_code]
    test rax, rax
    jz .fcp_full
    mov rsi, [rcx + PyFrame.disp_ip]
    test rsi, rsi
    jnz .fcp_have_ip
    mov rsi, [rcx + PyFrame.instr_ptr]
.fcp_have_ip:
    test rsi, rsi
    jz .fcp_full
    lea rax, [rax + PyCodeObject.co_code]
    sub rsi, rax
    js .fcp_full
    mov [rdi + PyFrameObject.f_lasti], rsi
    mov rax, FO_LINENO_LAZY
    mov [rdi + PyFrameObject.f_lineno], rax
    leave
    ret
.fcp_full:
    call frameobj_refresh_pos
    leave
    ret
END_FUNC frameobj_capture_pos

;; ============================================================================
;; frameobj_for(rdi = a live PyFrame*) -> rax = an OWNED PyFrameObject*, or 0
;;
;; The frame's own view if it has one, a new one otherwise.  Identity is the
;; contract: `sys._getframe() is sys._getframe()` inside one call, and a
;; trace function handed the same frame twice sees the f_trace it set the
;; first time.  bdb rests on both.
;; ============================================================================
global frameobj_for
DEF_FUNC frameobj_for
    mov rax, [rdi + PyFrame.frame_obj]
    test rax, rax
    jz .ffor_new
    INCREF rax
    leave
    ret
.ffor_new:
    call frameobj_new
    test rax, rax
    jz .ffor_done
    ; frameobj_new's reference is the FRAME's, held until frame_free detaches;
    ; the caller gets one of its own.  The frame has to own it, or a caller
    ; that drops the last reference takes the view down while the frame is
    ; still running -- and a trace function that set f_trace on it would find
    ; the frame untraced on the very next event.
    INCREF rax
.ffor_done:
    leave
    ret
END_FUNC frameobj_for

;; ============================================================================
;; frameobj_detach(rdi = a PyFrame* about to be recycled) -> nothing (the
;;   frame's view, if it has one, is left detached and complete)
;;
;; CPython's take_ownership.  Copy out everything that stops being readable
;; when the pool takes the frame back -- the line, the offset, the fast
;; locals -- and drop the two borrowed pointers.  What is left is a snapshot,
;; and every attribute still reads.
;;
;; The object may well outlive this: a traceback holds one, and so does a
;; debugger that kept a reference.
;; ============================================================================
FDT_EXC   equ 8
FDT_FRAME equ 24            ; + 1 push = 32, 16-aligned
global frameobj_detach
DEF_FUNC frameobj_detach, FDT_FRAME
    push rbx
    mov rbx, [rdi + PyFrame.frame_obj]
    test rbx, rbx
    jz .fdt_done
    mov qword [rdi + PyFrame.frame_obj], 0

    ; Protect any in-flight exception during unwinding: frameobj_for and
    ; frameobj_refresh_locals allocate GC-tracked objects and may trigger a
    ; collection whose finalizers execute Python.
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - FDT_EXC], rax
    test rax, rax
    jz .fdt_exc_saved
    mov qword [gs:ThreadState.current_exception], 0
.fdt_exc_saved:

    ; The position, while the IP is still meaningful.
    mov rdi, rbx
    call frameobj_capture_pos

    ; And f_back, while prev_frame is still readable.  A frame object that
    ; outlives its frame keeps a working chain outward -- which is what
    ; `sys._getframe()` returned from a function is for.
    cmp qword [rbx + PyFrameObject.f_back], 0
    jne .fdt_have_back
    mov rcx, [rbx + PyFrameObject.f_frame]
    test rcx, rcx
    jz .fdt_have_back
    mov rdi, [rcx + PyFrame.prev_frame]
    test rdi, rdi
    jz .fdt_have_back
    call frameobj_for
    test rax, rax
    jz .fdt_have_back
    mov [rbx + PyFrameObject.f_back], rax   ; takes over the reference
.fdt_have_back:

    ; Snapshot the raw fast-locals / cell slots while localsplus is still this
    ; frame's.  Keeping PyCellObject pointers intact instead of eagerly
    ; dereferencing them into f_locals means deleting a cell in an outer frame
    ; releases its value immediately even if this detached frame lives on in a
    ; traceback, and reading f.f_locals later observes the cell's live state.
    mov rcx, [rbx + PyFrameObject.f_frame]
    test rcx, rcx
    jz .fdt_drop
    cmp qword [rcx + PyFrame.locals], 0
    jne .fdt_drop
    mov rdi, rbx
    mov rsi, rcx
    call frameobj_snapshot_fast

.fdt_drop:
    mov qword [rbx + PyFrameObject.f_frame], 0
    ; And the frame's own reference goes with the frame.  Anything else
    ; holding one keeps a working snapshot; nothing else holding one frees it
    ; here, which is where a view nobody kept should go.
    mov rdi, rbx
    call obj_decref

    mov rax, [rbp - FDT_EXC]
    test rax, rax
    jz .fdt_done
    mov rdi, [gs:ThreadState.current_exception]
    mov [gs:ThreadState.current_exception], rax
    test rdi, rdi
    jz .fdt_done
    call obj_decref
.fdt_done:
    pop rbx
    leave
    ret
END_FUNC frameobj_detach

;; ============================================================================
;; frameobj_refresh_locals(rdi = a PyFrameObject*) -> rax = the dict, borrowed,
;;   or 0
;; Fails: 0?
;;
;; A frame using a locals DICT already has the real thing in f_locals and
;; needs nothing.  A frame using fast locals does not have a dict at all, so
;; one is built from localsplus and then UPDATED in place on every later read
;; -- in place because pdb writes `__return__` and `__exception__` into it and
;; expects to read them back, which a fresh dict each time would lose.  That
;; is CPython's PyFrame_FastToLocalsWithError, and it leaves extra keys alone
;; for the same reason.
;; ============================================================================
FRL_SELF  equ 8
FRL_FRESH equ 16
FRL_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL frameobj_refresh_locals, FRL_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - FRL_SELF], rdi
    mov rcx, [rbx + PyFrameObject.f_frame]
    test rcx, rcx
    jnz .frl_live
    ; Detached fast-locals frame: materialize/refresh f_locals from f_fast on
    ; demand (or allocate an empty dict if f_locals was cleared to 0 on detach).
    cmp qword [rbx + PyFrameObject.f_fast], 0
    jne .frl_detached_sync
    cmp qword [rbx + PyFrameObject.f_locals], 0
    jne .frl_asis
.frl_detached_sync:
    mov rdi, rbx
    call frameobj_sync_detached_locals
    jmp .frl_asis
.frl_live:
    cmp qword [rcx + PyFrame.locals], 0
    jne .frl_asis               ; a real locals mapping; the frame owns it

    mov rdi, rcx
    call frame_fast_to_locals
    test rax, rax
    jz .frl_asis
    mov [rbp - FRL_FRESH], rax

    ; Merge, rather than replace: whatever f_locals already is stays the
    ; object the caller saw last time.
    mov rbx, [rbp - FRL_SELF]
    mov rdi, [rbx + PyFrameObject.f_locals]
    test rdi, rdi
    jz .frl_adopt
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, dict_type
    jne .frl_adopt
    ; f_locals starts life pointing at f_globals for a fast-locals frame, and
    ; merging into the module dict would be a disaster.  Only a dict this
    ; function itself installed is merged into, which is the one whose
    ; identity is not f_globals.
    cmp rdi, [rbx + PyFrameObject.f_globals]
    je .frl_adopt
    mov rsi, [rbp - FRL_FRESH]
    call frameobj_merge_dict    ; err: tested once the fresh dict is released
    mov rbx, rax
    mov rdi, [rbp - FRL_FRESH]
    call obj_decref
    test rbx, rbx
    jz .frl_asis
    xor eax, eax                ; f_locals could not be brought up to date
    pop rbx
    leave
    ret

.frl_adopt:
    mov rdi, [rbx + PyFrameObject.f_locals]
    mov rax, [rbp - FRL_FRESH]
    mov [rbx + PyFrameObject.f_locals], rax
    test rdi, rdi
    jz .frl_asis
    call obj_decref

.frl_asis:
    mov rbx, [rbp - FRL_SELF]
    mov rcx, [rbx + PyFrameObject.f_frame]
    test rcx, rcx
    jz .frl_ret
    cmp qword [rcx + PyFrame.locals], 0
    jne .frl_ret
    cmp rcx, [gs:ThreadState.ts_trace_frame]
    jne .frl_ret
    mov qword [gs:ThreadState.ts_trace_flocals], 1
.frl_ret:
    mov rax, [rbx + PyFrameObject.f_locals]
    pop rbx
    leave
    ret
END_FUNC frameobj_refresh_locals

;; ============================================================================
;; frameobj_merge_dict(rdi = destination dict, rsi = source dict) -> nothing
;;   (the destination is updated in place)
;;
;; Every key of the source, written over the destination.  Keys the
;; destination has and the source does not are LEFT -- that is the whole
;; reason this is not a fresh dict.
;; ============================================================================
FMD_DST equ 8
FMD_SRC equ 16
FMD_I   equ 24
FMD_KEY equ 32
FMD_VAL equ 40
FMD_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL frameobj_merge_dict, FMD_FRAME
    mov [rbp - FMD_DST], rdi
    mov [rbp - FMD_SRC], rsi
    mov qword [rbp - FMD_I], 0
.fmd_loop:
    mov r8, [rbp - FMD_SRC]
    OBJ_LOCK r8
    mov rax, [rbp - FMD_I]
    cmp rax, [r8 + PyDictObject.dk_nentries]
    jae .fmd_unlock_done
    imul rcx, rax, DICT_ENTRY_SIZE
    add rcx, [r8 + PyDictObject.entries]
    mov rsi, [rcx + DictEntry.key]
    test rsi, rsi
    jz .fmd_unlock_next         ; empty or a tombstone
    mov rdx, [rcx + DictEntry.value]
    mov [rbp - FMD_KEY], rsi
    mov [rbp - FMD_VAL], rdx
    INCREF_V rsi, rax
    INCREF_V rdx, rax
    OBJ_UNLOCK r8
    mov rdi, [rbp - FMD_DST]
    call dict_set               ; err: checked below after dropping pinned pair
    push rax
    push rax
    mov rdi, [rbp - FMD_KEY]
    DECREF_V rdi, rcx
    mov rdi, [rbp - FMD_VAL]
    DECREF_V rdi, rcx
    pop rax
    pop rax
    cmp rax, -1
    je .fmd_fail
    jmp .fmd_next
.fmd_unlock_next:
    OBJ_UNLOCK r8
.fmd_next:
    inc qword [rbp - FMD_I]
    jmp .fmd_loop
.fmd_unlock_done:
    OBJ_UNLOCK r8
.fmd_done:
    xor eax, eax
    leave
    ret
.fmd_fail:                      ; the destination held a key that would not compare
    mov rax, -1
    leave
    ret
END_FUNC frameobj_merge_dict

;; ============================================================================
;; frameobj_setattr(rdi = self, rsi = name str, rdx = value Value, or 0 to
;;   delete) -> eax = 0 on success, -1 with an exception pending
;;
;; f_trace, f_trace_lines and f_trace_opcodes are what a debugger writes;
;; bdb sets f_trace on a caller's frame during set_trace and deletes it again
;; in set_continue, so the delete form is not optional.
;; ============================================================================
FSA_SELF  equ 8
FSA_NAME  equ 16
FSA_VAL   equ 24
FSA_FRAME equ 40            ; + 0 pushes = 40; padded to 48 below
DEF_FUNC_LOCAL frameobj_setattr, 48
    mov [rbp - FSA_SELF], rdi
    mov [rbp - FSA_NAME], rsi
    mov [rbp - FSA_VAL], rdx

    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "f_trace"
    call str_data_cmp
    test eax, eax
    jz .fsa_trace

    mov rdi, [rbp - FSA_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "f_trace_lines"
    call str_data_cmp
    test eax, eax
    jz .fsa_lines

    mov rdi, [rbp - FSA_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "f_trace_opcodes"
    call str_data_cmp
    test eax, eax
    jz .fsa_opcodes

    mov rdi, [rbp - FSA_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "f_lineno"
    call str_data_cmp
    test eax, eax
    jz .fsa_lineno

    ; CPython names the attribute and the type:
    ;   attribute 'f_code' of 'frame' objects is not writable
    TS_LEA rdi, ts_errbuf
    lea rsi, [rel fsa_ro_open]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - FSA_NAME]
    lea rsi, [rsi + PyStrObject.data]
    call rbt_append_cstr
    mov rdi, rax
    lea rsi, [rel fsa_ro_tail]
    call rbt_append_cstr
    lea rdi, [rel exc_AttributeError_type]
    TS_LEA rsi, ts_errbuf
    extern set_exception
    call set_exception
    jmp .fsa_fail

.fsa_trace:
    ; None is a delete, as it is in CPython: bdb assigns None to turn local
    ; tracing off as readily as it deletes the attribute.
    mov rax, [rbp - FSA_VAL]
    test rax, rax
    jz .fsa_trace_clear
    LOAD_NONE rcx
    cmp rax, rcx
    je .fsa_trace_clear
    INCREF_V rax, rcx
.fsa_trace_clear:
    mov rcx, [rbp - FSA_SELF]
    mov rdi, [rcx + PyFrameObject.f_trace]
    mov rax, [rbp - FSA_VAL]
    test rax, rax
    jz .fsa_trace_store
    LOAD_NONE rdx
    cmp rax, rdx
    jne .fsa_trace_store
    xor eax, eax
.fsa_trace_store:
    mov [rcx + PyFrameObject.f_trace], rax
    XDECREF_V rdi, rax          ; any Value: `frame.f_trace = 5` is accepted
    ; Whenever f_trace is set to a non-NULL callable on a live running frame
    ; (including replacing a stale f_trace after `continue` disabled global
    ; tracing, as in test_pdb_issue_20766), the rest of the current line must
    ; not re-fire 'line'.
    mov rdi, [rbp - FSA_SELF]
    call frameobj_seed_line
    jmp .fsa_ok

.fsa_lines:
    mov rdi, [rbp - FSA_VAL]
    call frameobj_flag_value
    ERR_M1 .fsa_fail
    mov rcx, [rbp - FSA_SELF]
    mov [rcx + PyFrameObject.f_trace_lines], rax
    jmp .fsa_ok

.fsa_opcodes:
    mov rdi, [rbp - FSA_VAL]
    call frameobj_flag_value
    ERR_M1 .fsa_fail
    mov rcx, [rbp - FSA_SELF]
    mov [rcx + PyFrameObject.f_trace_opcodes], rax
    extern opcode_trace_asked
    or [rel opcode_trace_asked], al
    jmp .fsa_ok

.fsa_lineno:
    mov rdi, [rbp - FSA_SELF]
    mov rsi, [rbp - FSA_VAL]
    extern systrace_set_lineno
    call systrace_set_lineno    ; err: returns 0 on success, -1 on error
    test eax, eax
    js .fsa_fail
    jmp .fsa_ok
.fsa_fail:
    mov rax, -1                 ; tp_setattr: -1 with the exception pending
    leave
    ret

.fsa_ok:
    xor eax, eax
    leave
    ret
END_FUNC frameobj_setattr

;; ============================================================================
;; frameobj_seed_line(rdi = a PyFrameObject*) -> nothing
;;
;; Start line tracking from where the frame is NOW: ft_prev and ft_line take
;; the current offset and line, so the instructions left on this line raise
;; no 'line' event and the next line does.  That is what CPython reports for
;; a frame that begins to be traced part-way through a line, whether by
;; `frame.f_trace = f` or by the `sys.settrace(f)` it is running.  A frame
;; with no local trace function, or one no longer running, is left alone.
;; ============================================================================
global frameobj_seed_line
DEF_FUNC frameobj_seed_line, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    cmp qword [rbx + PyFrameObject.f_trace], 0
    je .fsl_done
    cmp qword [rbx + PyFrameObject.f_frame], 0
    je .fsl_done
    call frameobj_refresh_pos
    mov rax, [rbx + PyFrameObject.f_lasti]
    sar rax, 1
    mov [rbx + PyFrameObject.ft_prev], rax
    test rax, rax
    jz .fsl_done                ; fresh entry at offset 0: keep ft_line at -1
    mov rax, [rbx + PyFrameObject.f_lineno]
    test rax, rax
    jle .fsl_done
    mov [rbx + PyFrameObject.ft_line], rax
.fsl_done:
    pop rbx
    leave
    ret
END_FUNC frameobj_seed_line

section .rodata
fsa_ro_open: db "attribute '", 0
fsa_ro_tail: db "' of 'frame' objects is not writable", 0
section .bss
section .text

;; ============================================================================
;; frameobj_flag_value(rdi = a Value, or 0) -> rax = 0 or 1
;; Fails: -1
;;
;; The truth of one of the two trace flags.  A delete reads as false.  A
;; __bool__ that raises is the assignment's failure, as CPython's is; reading
;; it as false left the exception pending behind a store that had succeeded.
;; ============================================================================
DEF_FUNC_LOCAL frameobj_flag_value
    test rdi, rdi
    jz .ffv_false               ; a delete reads as false
    extern obj_is_true
    call obj_is_true            ; err: its answer is this function's, -1 included
    leave
    ret
.ffv_false:
    xor eax, eax
    leave
    ret
END_FUNC frameobj_flag_value

;; ============================================================================
;; frameobj_traverse(rdi = self) -> nothing (each owned field visited)
;; frameobj_clear(rdi = self) -> nothing (the cycle-closing fields released)
;;
;; f_trace closes a cycle
;;
;; A debugger's trace function is a bound method of an object that holds the
;; frame, so frame -> f_trace -> Bdb -> botframe -> frame is the ordinary
;; shape rather than a corner case.  Without these the cycle leaks for the
;; life of the process.
;; ============================================================================
;; ============================================================================
;; frameobj_drop_fast(rdi = PyFrameObject*) -> void
;; Release and free the detached localsplus Value[] array, if present.
;; ============================================================================
DEF_FUNC_LOCAL frameobj_drop_fast, 8    ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov r12, [rdi + PyFrameObject.f_fast]
    test r12, r12
    jz .fdf_done
    mov r13, [rdi + PyFrameObject.f_nfast]
    mov qword [rdi + PyFrameObject.f_fast], 0
    mov qword [rdi + PyFrameObject.f_nfast], 0
    xor ebx, ebx
.fdf_loop:
    cmp rbx, r13
    jae .fdf_free
    mov rax, [r12 + rbx * 8]
    test rax, rax
    jz .fdf_next
    DECREF_V rax, rcx
.fdf_next:
    inc rbx
    jmp .fdf_loop
.fdf_free:
    mov rdi, r12
    call ap_free
.fdf_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC frameobj_drop_fast

;; ============================================================================
;; frameobj_snapshot_fast(rdi = PyFrameObject*, rsi = live PyFrame*) -> void
;; Copy localsplus[0..nlocalsplus-1] into f_fast, preserving PyCellObject*s.
;; Drops the initial f_locals == f_globals alias (setting f_locals = 0 for lazy
;; creation on read), and strips any cell keys from an already-materialized
;; f_locals dict so deleting an outer cell releases its value immediately.
;; ============================================================================
FSF_SELF   equ 8
FSF_FRAMEP equ 16
FSF_ARR    equ 24
FSF_N      equ 32
FSF_NAMES  equ 40
FSF_FRAME  equ 48           ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL frameobj_snapshot_fast, FSF_FRAME
    push rbx
    push r12
    mov [rbp - FSF_SELF], rdi
    mov [rbp - FSF_FRAMEP], rsi

    ; Drop any previous f_fast before installing a new snapshot.
    call frameobj_drop_fast

    ; If f_locals still holds the initial f_globals alias (never materialized),
    ; release it and leave f_locals = 0 so a detached frame that never has
    ; .f_locals read allocates no dict and drops the extra f_globals ref.
    mov rbx, [rbp - FSF_SELF]
    mov rdi, [rbx + PyFrameObject.f_locals]
    test rdi, rdi
    jz .fsf_locals_ok
    cmp rdi, [rbx + PyFrameObject.f_globals]
    jne .fsf_locals_ok
    mov qword [rbx + PyFrameObject.f_locals], 0
    call obj_decref
.fsf_locals_ok:
    mov rsi, [rbp - FSF_FRAMEP]
    mov eax, [rsi + PyFrame.nlocalsplus]
    test eax, eax
    jz .fsf_done
    mov [rbp - FSF_N], rax

    lea rdi, [rax * 8]
    call ap_malloc
    test rax, rax
    jz .fsf_done
    mov [rbp - FSF_ARR], rax

    mov rsi, [rbp - FSF_FRAMEP]
    mov r12, [rbp - FSF_N]
    xor ebx, ebx
.fsf_copy:
    cmp rbx, r12
    jae .fsf_install
    mov rcx, [rsi + PyFrame.localsplus + rbx * 8]
    mov [rax + rbx * 8], rcx
    test rcx, rcx
    jz .fsf_copy_next
    INCREF_V rcx, rdx
.fsf_copy_next:
    inc rbx
    jmp .fsf_copy

.fsf_install:
    mov rbx, [rbp - FSF_SELF]
    mov [rbx + PyFrameObject.f_fast], rax
    mov [rbx + PyFrameObject.f_nfast], r12

    ; If f_locals was already materialized as a dict while live, remove any
    ; cell-variable keys from it so f_locals does not pin stale cell values
    ; after an outer frame deletes the cell.  Reading f.f_locals later will
    ; re-populate live non-empty cells from f_fast.
    mov rdi, [rbx + PyFrameObject.f_locals]
    test rdi, rdi
    jz .fsf_done
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, dict_type
    jne .fsf_done
    mov rax, [rbx + PyFrameObject.f_code]
    test rax, rax
    jz .fsf_done
    mov rax, [rax + PyCodeObject.co_localsplusnames]
    test rax, rax
    jz .fsf_done
    mov [rbp - FSF_NAMES], rax
    cmp r12, [rax + PyTupleObject.ob_size]
    jbe .fsf_strip_init
    mov r12, [rax + PyTupleObject.ob_size]
.fsf_strip_init:
    xor ebx, ebx
.fsf_strip_loop:
    cmp rbx, r12
    jae .fsf_done
    mov rcx, [rbp - FSF_ARR]
    mov rax, [rcx + rbx * 8]
    test rax, rax
    jz .fsf_strip_next
    V_TEST_PTR rax, rdx
    ja .fsf_strip_next
    mov rdx, [rax + PyObject.ob_type]
    IS_TYPE rdx, cell_type
    jne .fsf_strip_next
    mov rax, [rbp - FSF_NAMES]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rsi, [rax + rbx * 8]
    mov rcx, [rbp - FSF_SELF]
    mov rdi, [rcx + PyFrameObject.f_locals]
    call dict_del_opt           ; err: str key miss returns -1 quietly
.fsf_strip_next:
    inc rbx
    jmp .fsf_strip_loop

.fsf_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC frameobj_snapshot_fast

;; ============================================================================
;; frameobj_sync_detached_locals(rdi = PyFrameObject*) -> void
;; Ensure f_locals is a dict and refresh it from f_fast, dereferencing cells
;; live (deleting keys whose cell is now empty).
;; ============================================================================
FSL_SELF  equ 8
FSL_DICT  equ 16
FSL_NAMES equ 24
FSL_N     equ 32
FSL_FRAME equ 40            ; + 3 pushes = 64, 16-aligned
DEF_FUNC_LOCAL frameobj_sync_detached_locals, FSL_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - FSL_SELF], rdi

    mov rax, [rdi + PyFrameObject.f_locals]
    test rax, rax
    jz .fsl_new_dict
    cmp rax, [rdi + PyFrameObject.f_globals]
    je .fsl_new_dict
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel dict_type]
    cmp rcx, rdx
    je .fsl_have_dict
.fsl_new_dict:
    call dict_new
    test rax, rax
    jz .fsl_done
    mov rbx, [rbp - FSL_SELF]
    mov rdi, [rbx + PyFrameObject.f_locals]
    mov [rbx + PyFrameObject.f_locals], rax
    test rdi, rdi
    jz .fsl_have_dict
    push rax
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
.fsl_have_dict:
    mov [rbp - FSL_DICT], rax
    mov rbx, [rbp - FSL_SELF]
    mov r12, [rbx + PyFrameObject.f_fast]
    test r12, r12
    jz .fsl_done
    mov r13, [rbx + PyFrameObject.f_nfast]
    test r13, r13
    jz .fsl_done
    mov rax, [rbx + PyFrameObject.f_code]
    test rax, rax
    jz .fsl_done
    mov rax, [rax + PyCodeObject.co_localsplusnames]
    test rax, rax
    jz .fsl_done
    mov [rbp - FSL_NAMES], rax
    cmp r13, [rax + PyTupleObject.ob_size]
    jbe .fsl_have_n
    mov r13, [rax + PyTupleObject.ob_size]
.fsl_have_n:
    mov [rbp - FSL_N], r13
    xor ebx, ebx
.fsl_loop:
    cmp rbx, [rbp - FSL_N]
    jae .fsl_done
    mov rax, [rbp - FSL_NAMES]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rsi, [rax + rbx * 8]    ; key = co_localsplusnames[i]
    mov rdx, [r12 + rbx * 8]    ; raw localsplus slot
    test rdx, rdx
    jz .fsl_delete              ; unbound slot
    V_TEST_PTR rdx, rcx
    ja .fsl_store
    mov rax, [rdx + PyObject.ob_type]
    IS_TYPE rax, cell_type
    jne .fsl_store
    mov rdx, [rdx + PyCellObject.ob_ref]
    test rdx, rdx
    jz .fsl_delete              ; cell was emptied
.fsl_store:
    mov rdi, [rbp - FSL_DICT]
    call dict_set               ; err: str key store only fails on OOM
    jmp .fsl_next
.fsl_delete:
    mov rdi, [rbp - FSL_DICT]
    call dict_del_opt           ; err: str key miss returns -1 quietly
.fsl_next:
    inc rbx
    jmp .fsl_loop
.fsl_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC frameobj_sync_detached_locals

;; ============================================================================
;; frameobj_traverse(rdi = self, r14 = visitproc) -> nothing
;; Visit all owned references including the detached localsplus snapshot.
;; ============================================================================
DEF_FUNC_LOCAL frameobj_traverse, 8        ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov rdi, [rbx + PyFrameObject.f_back]
    VISIT_PTR rdi
    mov rdi, [rbx + PyFrameObject.f_globals]
    VISIT_PTR rdi
    mov rdi, [rbx + PyFrameObject.f_locals]
    VISIT_PTR rdi
    mov rdi, [rbx + PyFrameObject.f_trace]
    VISIT_PTR rdi
    mov r12, [rbx + PyFrameObject.f_fast]
    test r12, r12
    jz .fot_done
    mov r13, [rbx + PyFrameObject.f_nfast]
    xor ebx, ebx
.fot_fast_loop:
    cmp rbx, r13
    jae .fot_done
    mov rdi, [r12 + rbx * 8]
    VISIT_V rdi, rax
    inc rbx
    jmp .fot_fast_loop
.fot_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC frameobj_traverse

;; ============================================================================
;; frameobj_clear(rdi = self) -> nothing (the cycle-closing fields released)
;;
;; Drop f_trace, f_back, f_fast, and f_locals so any GC cycle through a frame
;; is broken cleanly before dealloc.
;; ============================================================================
DEF_FUNC_LOCAL frameobj_clear, 8            ; 1 push, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    FRAMEOBJ_DROP f_trace
    FRAMEOBJ_DROP f_back
    mov rdi, rbx
    call frameobj_drop_fast
    FRAMEOBJ_DROP f_locals
    pop rbx
    leave
    ret
END_FUNC frameobj_clear

;; ============================================================================
;; frameobj_from_code(rdi = a code object or 0, rsi = the line, rdx = lasti)
;;   -> rax = a snapshot, or 0
;;
;; What a traceback entry can offer for tb_frame.  A traceback records the
;; code and the line and NOT the frame -- by the time anything looks, the
;; frame has been recycled -- so the globals are an empty dict rather than a
;; lie about which module it was.  CPython's traceback.py reads f_code and
;; f_globals; the first is right, and the second only costs it the source
;; line it would have looked up.
;; ============================================================================
FFC_CODE  equ 8
FFC_LINE  equ 16
FFC_LASTI equ 24
FFC_OBJ   equ 32
FFC_FRAME equ 48            ; + 0 pushes = 48
DEF_FUNC frameobj_from_code, FFC_FRAME
    mov [rbp - FFC_CODE], rdi
    mov [rbp - FFC_LINE], rsi
    mov [rbp - FFC_LASTI], rdx

    ; Through the collector, as frameobj_new is: the type carries
    ; TYPE_FLAG_HAVE_GC, so frameobj_dealloc frees at obj - GC_HEAD_SIZE and an
    ; ap_malloc'd one would hand the allocator a pointer sixteen bytes short of
    ; what it gave out.
    mov edi, PyFrameObject_size
    lea rsi, [rel frame_object_type]
    call gc_alloc               ; sets ob_ref_local = 1, ob_tid, and ob_type
    test rax, rax
    jz .ffc_fail
    mov [rbp - FFC_OBJ], rax
    mov qword [rax + PyFrameObject.f_back], 0
    ; Detached from birth: a traceback is looked at long after its frame went
    ; back on the pool.
    mov qword [rax + PyFrameObject.f_frame], 0
    mov qword [rax + PyFrameObject.f_trace], 0
    mov qword [rax + PyFrameObject.f_trace_lines], 1
    mov qword [rax + PyFrameObject.f_trace_opcodes], 0
    mov qword [rax + PyFrameObject.ft_line], -1
    mov qword [rax + PyFrameObject.ft_prev], -1
    mov qword [rax + PyFrameObject.f_fast], 0
    mov qword [rax + PyFrameObject.f_nfast], 0
    mov rcx, [rbp - FFC_CODE]
    mov [rax + PyFrameObject.f_code], rcx
    test rcx, rcx
    jz .ffc_no_code
    INCREF rcx
.ffc_no_code:
    mov rcx, [rbp - FFC_LINE]
    mov [rax + PyFrameObject.f_lineno], rcx
    ; The caller passes tb_lasti in bytes, matching f_lasti directly.
    mov rcx, [rbp - FFC_LASTI]
    mov [rax + PyFrameObject.f_lasti], rcx

    call dict_new
    test rax, rax
    jz .ffc_drop
    mov rcx, [rbp - FFC_OBJ]
    mov [rcx + PyFrameObject.f_globals], rax
    INCREF rax
    mov [rcx + PyFrameObject.f_locals], rax
    extern builtins_dict_global
    mov rax, [rel builtins_dict_global]
    test rax, rax
    jnz .ffc_have_builtins
    LOAD_NONE rax
.ffc_have_builtins:
    INCREF rax
    mov [rcx + PyFrameObject.f_builtins], rax
    ; Tracked once every field it traverses is filled.  A traceback's frame
    ; can be part of a cycle like any other -- the traceback holds the frame
    ; and the exception holds the traceback.
    mov rdi, rcx
    call gc_track
    mov rax, [rbp - FFC_OBJ]
    leave
    ret
.ffc_drop:
    mov rdi, [rbp - FFC_OBJ]
    call gc_dealloc
.ffc_fail:
    xor eax, eax
    leave
    ret
END_FUNC frameobj_from_code

;; ============================================================================
;; sys._getframe([depth]) -> a snapshot of the frame `depth` levels up
;;
;; Depth 0 is the caller's frame: a builtin has no Python frame of its own for
;; it to count.  The whole chain from there outward is snapshotted, because
;; f_back has to keep working after the live frames are gone.
;; ============================================================================

SGF_DEPTH equ 8
SGF_HEAD  equ 16
SGF_PREV  equ 24
SGF_FRAME equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC sys_getframe_func, SGF_FRAME
    push rbx
    cmp rsi, 1
    ja .sgf_args
    mov qword [rbp - SGF_DEPTH], 0
    test rsi, rsi
    jz .sgf_have_depth
    mov rdi, [rdi]
    call obj_as_index
    ERR_M1 .sgf_null
    ; CPython treats a negative depth as zero rather than refusing it.
    test rax, rax
    js .sgf_have_depth
    mov [rbp - SGF_DEPTH], rax
.sgf_have_depth:

    mov rbx, [gs:ThreadState.eval_saved_r12]
    test rbx, rbx
    jz .sgf_too_deep
.sgf_descend:
    cmp qword [rbp - SGF_DEPTH], 0
    je .sgf_at_frame
    mov rbx, [rbx + PyFrame.prev_frame]
    test rbx, rbx
    jz .sgf_too_deep
    dec qword [rbp - SGF_DEPTH]
    jmp .sgf_descend

.sgf_at_frame:
    ; One view; f_back walks outward from it on demand.
    mov rdi, rbx
    call frameobj_for
    test rax, rax
    jz .sgf_null
    mov rbx, rax
    extern audit_emit_cstr1
    CSTRING rdi, "sys._getframe"
    mov rsi, rbx
    call audit_emit_cstr1       ; err: tested below after decref
    test rax, rax
    jns .sgf_ok
    mov rdi, rbx
    call obj_decref
    jmp .sgf_null
.sgf_ok:
    mov rax, rbx
    pop rbx
    leave
    ret

.sgf_null:
    xor eax, eax
    pop rbx
    leave
    ret

.sgf_args:
    SET_EXC exc_TypeError_type, "_getframe() takes at most 1 argument"
    jmp .sgf_null

.sgf_too_deep:
    SET_EXC exc_ValueError_type, "call stack is not deep enough"
    pop rbx
    leave
    ret
END_FUNC sys_getframe_func

;; ============================================================================
;; sys._current_frames() -> {thread ident: frame}
;;
;; One entry for every thread that is running Python: its ident, as
;; _thread.get_ident() answers it, and the frame it is in.  CPython's is how
;; a monitor or a profiler takes a stack sample of every thread, and
;; threading, faulthandler and test.support all reach for it.
;;
;; The caller holds the GIL, so every other thread is stopped at a
;; checkpoint or inside a blocking call, and the frame its ThreadState names
;; is whole.  Each frame is the same snapshot sys._getframe(0) hands out,
;; because f_back has to keep working after the live frames are gone.
;; ============================================================================
SCF_DICT  equ 8
SCF_VIEW  equ 16
SCF_KEY   equ 24
SCF_NEXT  equ 32            ; the next ThreadState, read before Python can run
SCF_FRAME equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC sys_current_frames_func, SCF_FRAME
    push rbx
    extern audit_emit_cstr0
    CSTRING rdi, "sys._current_frames"
    call audit_emit_cstr0
    ERR_M1 .scf_fail
    call dict_new
    test rax, rax
    jz .scf_fail
    mov [rbp - SCF_DICT], rax

    extern tstate_list_head
    mov rbx, [rel tstate_list_head]
.scf_thread:
    test rbx, rbx
    jz .scf_done
    mov rax, [rbx + ThreadState.ts_next]
    mov [rbp - SCF_NEXT], rax
    mov rdi, [rbx + ThreadState.eval_saved_r12]
    test rdi, rdi
    jz .scf_next                ; a thread with no Python frame yet, or left
    call frameobj_for
    test rax, rax
    jz .scf_drop
    mov [rbp - SCF_VIEW], rax

    mov rdi, [rbx + ThreadState.ts_ident]
    call val_from_i64
    mov [rbp - SCF_KEY], rax

    mov rdi, [rbp - SCF_DICT]
    mov rsi, [rbp - SCF_KEY]
    mov rdx, [rbp - SCF_VIEW]
    call dict_set_str               ; takes its own references
    mov rax, [rbp - SCF_KEY]
    DECREF_V rax, rcx
    mov rdi, [rbp - SCF_VIEW]
    call obj_decref
.scf_next:
    mov rbx, [rbp - SCF_NEXT]
    jmp .scf_thread
.scf_done:
    mov rax, [rbp - SCF_DICT]
    pop rbx
    leave
    ret
.scf_drop:
    mov rdi, [rbp - SCF_DICT]
    call obj_decref
.scf_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sys_current_frames_func

;; ============================================================================
;; sys._getframemodulename([depth]) -> the __name__ of that frame's globals
;;
;; What warnings._deprecated actually wants; CPython added it in 3.12 for
;; exactly this, so the common case need not build a frame object at all.
;; ============================================================================
SGM_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC sys_getframemodulename_func, SGM_FRAME
    push rbx
    xor ecx, ecx
    test rsi, rsi
    jz .sgm_have_depth
    mov rdi, [rdi]
    call obj_as_index
    ERR_M1 .sgm_fail
    mov rcx, rax
.sgm_have_depth:
    mov rbx, rcx
    mov rdi, rbx
    call val_from_i64
    push rax
    sub rsp, 8
    CSTRING rdi, "sys._getframemodulename"
    mov rsi, rax
    call audit_emit_cstr1       ; err: tested below after decref
    mov rcx, rax
    add rsp, 8
    pop rdi
    push rcx
    sub rsp, 8
    DECREF_V rdi, rdx
    add rsp, 8
    pop rcx
    test rcx, rcx
    js .sgm_fail
    mov rcx, rbx
    mov rbx, [gs:ThreadState.eval_saved_r12]
.sgm_descend:
    test rbx, rbx
    jz .sgm_none
    test rcx, rcx
    jz .sgm_at_frame
    mov rbx, [rbx + PyFrame.prev_frame]
    dec rcx
    jmp .sgm_descend
.sgm_at_frame:
    mov rdi, [rbx + PyFrame.globals]
    test rdi, rdi
    jz .sgm_none
    CSTRING rsi, "__name__"
    push rdi
    sub rsp, 8
    mov rdi, rsi
    call str_from_cstr_heap
    add rsp, 8
    pop rdi
    push rax
    sub rsp, 8
    mov rsi, rax
    call dict_get       ; err: tested at .sgm_miss, once the key is released
    add rsp, 8
    pop rcx
    push rax
    sub rsp, 8
    mov rdi, rcx
    call obj_decref             ; the key
    add rsp, 8
    pop rax
    test rax, rax
    jz .sgm_miss
    pop rbx
    leave
    ret
.sgm_none:
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.sgm_fail:                      ; the depth or the audit hook refused; pending
    xor eax, eax
    pop rbx
    leave
    ret
.sgm_miss:                      ; no __name__, or the globals could not be searched
    cmp qword [gs:ThreadState.current_exception], 0
    je .sgm_none
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sys_getframemodulename_func

;; ============================================================================
;; frameobj_dealloc(rdi = PyFrameObject*) -> void
;; Detach from any live PyFrame, release owned refs, and free via gc_dealloc.
;; ============================================================================
DEF_FUNC_LOCAL frameobj_dealloc, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    ; The frame's back-pointer is borrowed and must not outlive this object.
    ; Miss this and the PyFrame hands the next frameobj_for a freed pointer.
    mov rcx, [rbx + PyFrameObject.f_frame]
    test rcx, rcx
    jz .fod_detached
    mov qword [rbx + PyFrameObject.f_frame], 0
    mov qword [rcx + PyFrame.frame_obj], 0
.fod_detached:
    FRAMEOBJ_DROP f_back
    FRAMEOBJ_DROP f_code
    FRAMEOBJ_DROP f_globals
    FRAMEOBJ_DROP f_locals
    mov rdi, [rbx + PyFrameObject.f_builtins]
    test rdi, rdi
    jz .fod_no_blt
    mov qword [rbx + PyFrameObject.f_builtins], 0
    DECREF_V rdi, rcx
.fod_no_blt:
    FRAMEOBJ_DROP f_trace
    mov rdi, rbx
    call frameobj_drop_fast
    ; gc_dealloc, not ap_free: the object carries a PyGC_Head and may still be
    ; in a generation list.
    mov rdi, rbx
    extern gc_dealloc
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC frameobj_dealloc

;; ============================================================================
;; frameobj_getattr(rdi = PyFrameObject*, rsi = PyStrObject* name) -> rax = Value or 0
;; Resolve frame attributes (f_back, f_code, f_globals, f_builtins, f_trace,
;; f_trace_lines, f_trace_opcodes, f_locals, f_lineno, f_lasti).
;; ============================================================================
FOG_SELF  equ 8
FOG_NAME  equ 16
FOG_FRAME equ 32            ; + 0 pushes = 32
DEF_FUNC frameobj_getattr, FOG_FRAME
    mov [rbp - FOG_SELF], rdi
    mov [rbp - FOG_NAME], rsi
    lea rdi, [rsi + PyStrObject.data]

    mov rdi, [rbp - FOG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "f_back"
    call str_data_cmp
    test eax, eax
    jz .fog_back

    mov rdi, [rbp - FOG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "f_code"
    call str_data_cmp
    test eax, eax
    jnz .fog_not_code
    extern audit_emit_cstr2
    CSTRING rdi, "object.__getattr__"
    mov rsi, [rbp - FOG_SELF]
    mov rdx, [rbp - FOG_NAME]
    call audit_emit_cstr2
    ERR_M1 .fog_audit_fail
    mov rax, [rbp - FOG_SELF]
    mov rax, [rax + PyFrameObject.f_code]
    test rax, rax
    jz .fog_code_none
    INCREF_V rax, rcx
    leave
    ret
.fog_code_none:
    LOAD_NONE rax
    leave
    ret
.fog_audit_fail:
    RET_NULL
    leave
    ret
.fog_not_code:
    FRAMEOBJ_ATTR "f_globals",  f_globals
    mov rdi, [rbp - FOG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "f_builtins"
    call str_data_cmp
    test eax, eax
    jnz .fog_not_blt
    mov rax, [rbp - FOG_SELF]
    mov rax, [rax + PyFrameObject.f_builtins]
    test rax, rax
    jz .fog_blt_none
    INCREF_V rax, rcx
    leave
    ret
.fog_blt_none:
    LOAD_NONE rax
    leave
    ret
.fog_not_blt:
    FRAMEOBJ_ATTR "f_trace",    f_trace

    FRAMEOBJ_FLAG "f_trace_lines",   f_trace_lines
    FRAMEOBJ_FLAG "f_trace_opcodes", f_trace_opcodes

    ; f_locals is not a plain field on a LIVE view: the frame's fast locals
    ; are the truth and the dict is a copy of them, so it is rebuilt on each
    ; read.  pdb writes __return__ into it and reads it back, so the dict has
    ; to be the same object each time -- the refresh updates in place rather
    ; than allocating a second one.
    mov rdi, [rbp - FOG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "f_locals"
    call str_data_cmp
    test eax, eax
    jz .fog_locals

    lea rdi, [rsi + PyStrObject.data]
    mov rdi, [rbp - FOG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "f_lineno"
    call str_data_cmp
    test eax, eax
    jz .fog_lineno
    mov rdi, [rbp - FOG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "f_lasti"
    call str_data_cmp
    test eax, eax
    jz .fog_lasti

    ; Unknown: NULL, so the caller decides -- the contract every other
    ; tp_getattr here keeps.
    RET_NULL
    leave
    ret

.fog_back:
    ; Linked on demand.  Building the chain at construction would walk the
    ; whole stack every time a hook asked for one frame, and a debugger asks
    ; for one per event; leaving it unlinked was worse -- bdb sets
    ; `self.botframe = frame.f_back` on the first call event and then compares
    ; every later frame against it, so a None there made it re-arm on every
    ; call and never report one.
    mov rax, [rbp - FOG_SELF]
    mov rcx, [rax + PyFrameObject.f_back]
    test rcx, rcx
    jnz .fog_back_have
    mov rcx, [rax + PyFrameObject.f_frame]
    test rcx, rcx
    jz .fog_back_none           ; detached: what it was left with is all there is
    mov rdi, [rcx + PyFrame.prev_frame]
    test rdi, rdi
    jz .fog_back_none
    call frameobj_for
    test rax, rax
    jz .fog_back_none
    mov rcx, [rbp - FOG_SELF]
    mov [rcx + PyFrameObject.f_back], rax   ; takes over the reference
    mov rcx, rax
.fog_back_have:
    mov rax, rcx
    INCREF rax
    leave
    ret
.fog_back_none:
    LOAD_NONE rax
    leave
    ret

.fog_locals:
    mov rdi, [rbp - FOG_SELF]
    mov rax, [rdi + PyFrameObject.f_frame]
    test rax, rax
    jz .fog_locals_refresh
    cmp qword [rax + PyFrame.locals], 0
    je .fog_locals_refresh
    mov rdi, rax
    extern frame_has_bound_fast
    call frame_has_bound_fast
    test eax, eax
    jz .fog_locals_refresh
    mov rdi, [rbp - FOG_SELF]
    mov rdi, [rdi + PyFrameObject.f_frame]
    call frame_fast_to_locals
    ERR_PENDING .fog_locals_raised
    test rax, rax
    jz .fog_locals_none
    leave
    ret
.fog_locals_refresh:
    mov rdi, [rbp - FOG_SELF]
    call frameobj_refresh_locals
    ERR_PENDING .fog_locals_raised
    test rax, rax
    jz .fog_locals_none
    INCREF rax
    leave
    ret
.fog_locals_none:
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.fog_locals_raised:
    xor eax, eax
    leave
    ret

.fog_lineno:
    mov rdi, [rbp - FOG_SELF]
    call frameobj_refresh_pos
    mov rax, [rbp - FOG_SELF]
    mov rdi, [rax + PyFrameObject.f_lineno]
    test rdi, rdi
    js .fog_lineno_none
    call val_from_i64
    leave
    ret
.fog_lineno_none:
    LOAD_NONE rax
    leave
    ret
.fog_lasti:
    mov rdi, [rbp - FOG_SELF]
    call frameobj_refresh_pos
    mov rax, [rbp - FOG_SELF]
    mov rdi, [rax + PyFrameObject.f_lasti]
    call val_from_i64
    leave
    ret
END_FUNC frameobj_getattr

;; ============================================================================
;; frameobj_method_clear(rdi = args, rsi = nargs) -> rax = Value, None
;;
;; `frame.clear()` drops what the frame holds so that a reference cycle through
;; a traceback can be broken.  traceback.clear_frames() calls it on every entry
;; of a traceback, and unittest's assertRaises calls THAT in its __exit__ --
;; which is why its absence stopped nearly every test CPython ships.
;;
;; An EXECUTING frame raises RuntimeError, a suspended generator's frame is
;; closed (running finally blocks and setting gi_frame to None), and a detached
;; snapshot (such as a traceback entry) is cleared directly, matching CPython.
;;
;; What a detached frame owns and this releases: f_locals, the snapshot
;; frameobj_detach copied out of localsplus, and f_trace.  f_back, f_code,
;; f_globals and f_builtins are NOT released: CPython keeps them, and a
;; traceback that has been cleared still renders its own lines.
;; ============================================================================
FMC_SELF  equ 8
FMC_GEN   equ 16
FMC_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC frameobj_method_clear, FMC_FRAME
    cmp rsi, 1
    jne .fmc_arity
    mov rax, [rdi]
    mov [rbp - FMC_SELF], rax

    ; A frame still attached to a live PyFrame is usually executing, and
    ; clearing one is refused.  A SUSPENDED GENERATOR is the exception:
    ; CPython closes it -- the finally blocks run, gi_frame becomes None, and
    ; a later next() raises StopIteration.
    mov rcx, [rax + PyFrameObject.f_frame]
    test rcx, rcx
    jz .fmc_detached
    mov rcx, [rcx + PyFrame.gen_owner]
    test rcx, rcx
    jz .fmc_executing
    cmp qword [rcx + PyGenObject.gi_running], 0
    jne .fmc_executing
    ; Pin gen_owner: PyFrame.gen_owner is borrowed, and warning hooks or
    ; finally blocks inside gen_close may drop the caller's last reference.
    mov [rbp - FMC_GEN], rcx
    INCREF rcx
    ; Clearing the frame of a never-started coroutine emits the unawaited
    ; RuntimeWarning before gen_close detaches gi_frame.
    cmp qword [rcx + PyGenObject.gi_started], 0
    jne .fmc_close_gen
    extern coro_type
    IS_OBJ_TYPE rcx, coro_type
    jne .fmc_close_gen
    mov rdi, rcx
    extern gc_mark_finalized
    call gc_mark_finalized
    test eax, eax
    jnz .fmc_close_gen_reload
    mov rdi, [rbp - FMC_GEN]
    extern coro_warn_never_awaited
    call coro_warn_never_awaited
.fmc_close_gen_reload:
    mov rcx, [rbp - FMC_GEN]
.fmc_close_gen:
    ; Close it, which is the whole of what CPython's clear() does for one.
    mov rdi, rcx
    extern gen_close
    call gen_close              ; err: checked below after dropping FMC_GEN pin
    push rax
    sub rsp, 8
    mov rdi, [rbp - FMC_GEN]
    call obj_decref
    add rsp, 8
    pop rax
    ERR_NULL .fmc_failed        ; a finally block raised: that is the answer
    mov rax, [rbp - FMC_SELF]
    mov qword [rax + PyFrameObject.f_frame], 0
.fmc_detached:
    mov rdi, rax
    call frameobj_drop_fast
    mov rax, [rbp - FMC_SELF]
    cmp qword [rax + PyFrameObject.f_locals], 0
    je .fmc_no_locals
    ; The frame's hold on its locals mapping is dropped, and a fresh empty
    ; dict takes its place: CPython's f_locals reads {} after clear(), not
    ; None.  The old mapping is RELEASED, never emptied in place -- for a
    ; frame running module-level code (exec, eval, a module body) it is the
    ; caller's own dict, often the module's globals, and unittest's
    ; assertRaises clears every frame of the traceback it catches.
    call dict_new
    test rax, rax
    jz .fmc_failed              ; out of memory, already recorded
    mov rcx, [rbp - FMC_SELF]
    mov rdi, [rcx + PyFrameObject.f_locals]
    mov [rcx + PyFrameObject.f_locals], rax
    call obj_decref             ; may run user code: nothing live is held
.fmc_no_locals:
    mov rax, [rbp - FMC_SELF]
    mov rdi, [rax + PyFrameObject.f_trace]
    test rdi, rdi
    jz .fmc_done
    mov qword [rax + PyFrameObject.f_trace], 0
    DECREF_V rdi, rax
.fmc_done:
    LOAD_NONE rax
    INCREF rax
    leave
    ret

.fmc_executing:
    extern exc_RuntimeError_type
    SET_EXC exc_RuntimeError_type, "cannot clear an executing frame"
.fmc_failed:
    xor eax, eax
    leave
    ret
.fmc_arity:
    dec rsi                     ; the count CPython reports excludes self
    CSTRING rdi, "clear() takes no arguments ("
    CSTRING rdx, " given)"
    extern set_type_error_counted
    call set_type_error_counted
    leave
    ret
END_FUNC frameobj_method_clear

;; ============================================================================
;; frameobj_repr(rdi = PyFrameObject*) -> rax = PyStrObject*
;; Fails: 0
;; Formats "<frame at 0x..., file '...', line N, code name>".
;; ============================================================================
FRR_SELF  equ 8
FRR_FNR   equ 16
FRR_BUF   equ 24
FRR_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL frameobj_repr, FRR_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - FRR_SELF], rbx

    call frameobj_refresh_pos
    mov r12, [rbx + PyFrameObject.f_code]
    test r12, r12
    jz .frr_fallback

    mov rdi, [r12 + PyCodeObject.co_filename]
    test rdi, rdi
    jz .frr_fallback
    extern obj_repr
    call obj_repr
    ERR_NULL .frr_fail
    mov [rbp - FRR_FNR], rax

    mov rdx, [rax + PyStrObject.ob_size]
    mov rcx, [r12 + PyCodeObject.co_name]
    test rcx, rcx
    jz .frr_no_name
    add rdx, [rcx + PyStrObject.ob_size]
.frr_no_name:
    lea rdi, [rdx + 96]
    mov [rbp - FRR_BUF], rdi    ; save capacity
    call ap_malloc
    mov rcx, [rbp - FRR_BUF]    ; capacity
    mov [rbp - FRR_BUF], rax    ; buffer

    mov rdi, rax                ; buf
    mov rsi, rcx                ; cap
    CSTRING rdx, "<frame at 0x%lx, file %s, line %ld, code %s>"
    mov rcx, [rbp - FRR_SELF]   ; %lx
    mov r8, [rbp - FRR_FNR]
    lea r8, [r8 + PyStrObject.data] ; %s (repr of filename)
    mov r9, [rbx + PyFrameObject.f_lineno] ; %ld
    mov rax, [r12 + PyCodeObject.co_name]
    test rax, rax
    jz .frr_qname
    lea rax, [rax + PyStrObject.data]
    jmp .frr_do_fmt
.frr_qname:
    CSTRING rax, "?"
.frr_do_fmt:
    sub rsp, 16
    mov [rsp], rax              ; 7th arg: code name
    xor eax, eax
    extern snprintf
    call snprintf
    add rsp, 16

    mov rdi, [rbp - FRR_FNR]
    call obj_decref

    mov rdi, [rbp - FRR_BUF]
    call str_from_cstr_heap
    mov [rbp - FRR_FNR], rax
    mov rdi, [rbp - FRR_BUF]
    call ap_free
    mov rax, [rbp - FRR_FNR]
    pop r12
    pop rbx
    leave
    ret

.frr_fallback:
    CSTRING rdi, "<frame object>"
    extern str_from_cstr
    call str_from_cstr
    pop r12
    pop rbx
    leave
    ret
.frr_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC frameobj_repr

section .data
align 8
global frame_object_type
frame_object_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq fo_name                  ; tp_name
    dq PyFrameObject_size       ; tp_basicsize
    dq frameobj_dealloc         ; tp_dealloc
    dq frameobj_repr            ; tp_repr
    dq frameobj_repr            ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq frameobj_getattr         ; tp_getattr
    dq frameobj_setattr         ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL ; tp_flags
    dq 0                        ; tp_bases
    dq frameobj_traverse        ; tp_traverse
    dq frameobj_clear           ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .rodata
fo_name: db "frame", 0
