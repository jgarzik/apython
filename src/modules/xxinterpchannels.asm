; xxinterpchannels.asm - the _xxinterpchannels module.
;
; Process-global cross-interpreter FIFO channels of XID-encoded shareable data,
; matching CPython 3.12's Modules/_xxinterpchannelsmodule.c state machine:
;   - Single leaf futex xxch_lock protects the channel registry and channel
;     queues/associations (never held across Python callbacks or XID encode/restore).
;   - ChannelRef tracks objcount of live ChannelID objects; dropping the last
;     ChannelID destroys the channel automatically.
;   - Per-interpreter send/recv associations track open/closed ends; closing
;     the send end of a non-empty channel enters closing state so recv() can
;     drain remaining items before final close.
;   - Destroying an interpreter drops its queued items and associations.

%include "interpstate.inc"
%include "macros.inc"
%include "object.inc"
%include "clinic.inc"
%include "sync.inc"

extern ap_malloc
extern ap_free
extern ap_memset
extern ap_memcpy
extern ap_strlen
extern xid_encode
extern xid_restore
extern xid_free
extern xx_id_make
extern xx_snapshot_interp_ids
extern gc_alloc
extern gc_track
extern gc_untrack
extern gc_dealloc
extern obj_decref
extern obj_incref
extern obj_as_index
extern obj_is_true
extern obj_hash
extern val_from_i64
extern int_fits_i64
extern int_to_i64
extern int_base_str
extern math_to_double
extern set_exception
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_RuntimeError_type
extern str_from_cstr_heap
extern str_intern_cstr
extern str_concat
extern list_new
extern list_append
extern dict_new
extern dict_set_str
extern dict_add_getset
extern core_publish_str
extern tuple_new
extern instance_setattr
extern type_type
extern int_type
extern float_type
extern type_stamp_methods
extern type_from_parts
extern builtin_func_new
extern module_new
extern clinic_bind

; ChannelRef (process-global linked list under xxch_lock)
CREF_ID       equ 0
CREF_CHAN     equ 8
CREF_OBJCOUNT equ 16
CREF_NEXT     equ 24
CREF_SIZE     equ 32

; Channel state (heap, freed on close or destroy)
CHAN_FIRST    equ 0
CHAN_LAST     equ 8
CHAN_COUNT    equ 16
CHAN_SEND_END equ 24
CHAN_RECV_END equ 32
CHAN_NSEND    equ 40
CHAN_NRECV    equ 48
CHAN_OPEN     equ 56            ; dword
CHAN_CLOSING  equ 60            ; dword
CHAN_SIZE     equ 64

; ChanItem (FIFO queue node)
CITEM_NEXT    equ 0
CITEM_XID     equ 8
CITEM_INTERP  equ 16
CITEM_SIZE    equ 24

; ChanEnd (interpreter association node)
CEND_NEXT     equ 0
CEND_INTERP   equ 8
CEND_OPEN     equ 16            ; dword
CEND_SIZE     equ 24

; ChannelID instance: OB_HEAD (24) + id + end + resolve
CID_ID        equ 24
CID_END       equ 32
CID_RESOLVE   equ 40
CID_SIZE      equ 48

CH_BOTH       equ 0
CH_SEND       equ 1
CH_RECV       equ -1

CH_OK           equ 0
CH_ERR_OOM      equ -1
CH_ERR_NOTFOUND equ -2
CH_ERR_CLOSED   equ -3
CH_ERR_EMPTY    equ -5
CH_ERR_NOTEMPTY equ -6

section .bss
alignb 64
xxch_lock:         resd 1
alignb 8
xxch_head:         resq 1
xxch_numopen:      resq 1
xxch_next_id:      resq 1
xxch_err_base:     resq 1
xxch_err_notfound: resq 1
xxch_err_closed:   resq 1
xxch_err_empty:    resq 1
xxch_err_notempty: resq 1

section .rodata
xxch_n_create:          db "create", 0
xxch_n_destroy:         db "destroy", 0
xxch_n_list_all:        db "list_all", 0
xxch_n_list_interps:    db "list_interpreters", 0
xxch_n_send:            db "send", 0
xxch_n_recv:            db "recv", 0
xxch_n_close:           db "close", 0
xxch_n_release:         db "release", 0
xxch_n_channel_id:      db "_channel_id", 0
xxch_n_ChannelID:       db "ChannelID", 0
xxch_n_ChannelError:    db "ChannelError", 0
xxch_n_ChannelNotFound: db "ChannelNotFoundError", 0
xxch_n_ChannelClosed:   db "ChannelClosedError", 0
xxch_n_ChannelEmpty:    db "ChannelEmptyError", 0
xxch_n_ChannelNotEmpty: db "ChannelNotEmptyError", 0
xxch_n_end:             db "end", 0
xxch_n_send_end:        db "send", 0
xxch_n_recv_end:        db "recv", 0
xxch_n_module:          db "_xxinterpchannels", 0
xxch_n_dunder_module:   db "__module__", 0
xxch_n_dunder_int:      db "__int__", 0
xxch_n_dunder_index:    db "__index__", 0
xxch_s_send:            db "send", 0
xxch_s_recv:            db "recv", 0
xxch_s_both:            db "both", 0
xxch_tp_name:           db "_xxinterpchannels.ChannelID", 0
xxch_msg_pfx:           db "channel ", 0
xxch_msg_notfound:      db " not found", 0
xxch_msg_closed:        db " is closed", 0
xxch_msg_empty:         db " is empty", 0
xxch_msg_notempty:      db " is not empty", 0
xxch_msg_oom:           db "out of memory", 0
xxch_msg_neg:           db "channel ID must be a non-negative int", 0
xxch_msg_both_false:    db "'send' and 'recv' cannot both be False", 0
xxch_msg_noargs:        db "takes no arguments", 0

section .text

;; ============================================================================
;; xxch_raise_err(edi = CH_ERR_*, rsi = int64 cid) -> rax = 0
;; Sets the exact CPython 3.12 exception type and "channel <cid> ..." message.
;; ============================================================================
XRE_TYPE  equ 8
XRE_SFX   equ 16
XRE_DIG   equ 24
XRE_DLEN  equ 32
XRE_SLEN  equ 40
XRE_FRAME equ 48                ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL xxch_raise_err, XRE_FRAME
    push rbx
    push r12
    mov r12, rsi                ; cid

    cmp edi, CH_ERR_NOTFOUND
    je .nf
    cmp edi, CH_ERR_CLOSED
    je .cl
    cmp edi, CH_ERR_EMPTY
    je .em
    cmp edi, CH_ERR_NOTEMPTY
    je .ne
    lea rdi, [rel exc_RuntimeError_type]
    lea rsi, [rel xxch_msg_oom]
    call set_exception
    jmp .ret0
.nf:
    mov rax, [rel xxch_err_notfound]
    lea rcx, [rel xxch_msg_notfound]
    jmp .fmt
.cl:
    mov rax, [rel xxch_err_closed]
    lea rcx, [rel xxch_msg_closed]
    jmp .fmt
.em:
    mov rax, [rel xxch_err_empty]
    lea rcx, [rel xxch_msg_empty]
    jmp .fmt
.ne:
    mov rax, [rel xxch_err_notempty]
    lea rcx, [rel xxch_msg_notempty]
.fmt:
    mov [rbp - XRE_TYPE], rax
    mov [rbp - XRE_SFX], rcx

    mov rdi, r12
    call val_from_i64
    mov rdi, rax
    mov esi, 10
    xor edx, edx
    call int_base_str
    mov [rbp - XRE_DIG], rax
    mov rdi, rax
    call ap_strlen
    mov [rbp - XRE_DLEN], rax
    mov rdi, [rbp - XRE_SFX]
    call ap_strlen
    mov [rbp - XRE_SLEN], rax

    ; "channel " (8) + dlen + slen + 1
    mov rdi, [rbp - XRE_DLEN]
    add rdi, [rbp - XRE_SLEN]
    add rdi, 9
    call ap_malloc
    mov rbx, rax
    mov rdi, rbx
    lea rsi, [rel xxch_msg_pfx]
    mov edx, 8
    call ap_memcpy
    lea rdi, [rbx + 8]
    mov rsi, [rbp - XRE_DIG]
    mov rdx, [rbp - XRE_DLEN]
    call ap_memcpy
    mov rcx, [rbp - XRE_DLEN]
    lea rdi, [rbx + 8 + rcx]
    mov rsi, [rbp - XRE_SFX]
    mov rdx, [rbp - XRE_SLEN]
    inc rdx                     ; include NUL
    call ap_memcpy

    mov rdi, [rbp - XRE_TYPE]
    mov rsi, rbx
    call set_exception
    mov rdi, rbx
    call ap_free
    mov rdi, [rbp - XRE_DIG]
    call ap_free
.ret0:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_raise_err

;; ============================================================================
;; xxch_parse_cid(rdi = Value) -> rax = non-negative int64 cid, or -1 on error
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL xxch_parse_cid
    V_TEST_PTR rdi, rax
    ja .by_index
    IS_OBJ_TYPE rdi, xxch_channelid_type
    jne .by_index
    mov rax, [rdi + CID_ID]
    leave
    ret
.by_index:
    call obj_as_index           ; err: checked via current_exception below
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    test rax, rax
    js .neg
    leave
    ret
.neg:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel xxch_msg_neg]
    call set_exception
.fail:
    mov rax, -1
    leave
    ret
END_FUNC xxch_parse_cid

;; ============================================================================
;; xxch_ref_find_locked(rdi = id, rsi = &prev or 0) -> rax = ChannelRef* or 0
;; Caller must hold xxch_lock.
;; ============================================================================
DEF_FUNC_LOCAL xxch_ref_find_locked
    xor r8d, r8d                ; prev = NULL
    mov rax, [rel xxch_head]
.loop:
    test rax, rax
    jz .done
    cmp [rax + CREF_ID], rdi
    je .done
    mov r8, rax
    mov rax, [rax + CREF_NEXT]
    jmp .loop
.done:
    test rsi, rsi
    jz .ret
    mov [rsi], r8
.ret:
    leave
    ret
END_FUNC xxch_ref_find_locked

;; ============================================================================
;; xxch_end_find(rdi = ChanEnd* head, rsi = interp_id, rdx = &prev or 0)
;;   -> rax = ChanEnd* or 0
;; ============================================================================
DEF_FUNC_LOCAL xxch_end_find
    xor r8d, r8d
    mov rax, rdi
.loop:
    test rax, rax
    jz .done
    cmp [rax + CEND_INTERP], rsi
    je .done
    mov r8, rax
    mov rax, [rax + CEND_NEXT]
    jmp .loop
.done:
    test rdx, rdx
    jz .ret
    mov [rdx], r8
.ret:
    leave
    ret
END_FUNC xxch_end_find

;; ============================================================================
;; xxch_end_add(rdi = Channel*, rsi = ChanEnd* prev, rdx = interp_id, ecx = send)
;;   -> rax = ChanEnd* or 0
;; ============================================================================
XEA_CH    equ 8
XEA_PREV  equ 16
XEA_ID    equ 24
XEA_SEND  equ 32
XEA_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL xxch_end_add, XEA_FRAME
    mov [rbp - XEA_CH], rdi
    mov [rbp - XEA_PREV], rsi
    mov [rbp - XEA_ID], rdx
    mov [rbp - XEA_SEND], ecx

    mov edi, CEND_SIZE
    call ap_malloc
    test rax, rax
    jz .done
    mov qword [rax + CEND_NEXT], 0
    mov rdx, [rbp - XEA_ID]
    mov [rax + CEND_INTERP], rdx
    mov dword [rax + CEND_OPEN], 1

    mov rdi, [rbp - XEA_CH]
    mov rsi, [rbp - XEA_PREV]
    mov ecx, [rbp - XEA_SEND]
    test rsi, rsi
    jnz .link_prev
    test ecx, ecx
    jz .head_recv
    mov [rdi + CHAN_SEND_END], rax
    jmp .inc_cnt
.head_recv:
    mov [rdi + CHAN_RECV_END], rax
    jmp .inc_cnt
.link_prev:
    mov [rsi + CEND_NEXT], rax
.inc_cnt:
    test ecx, ecx
    jz .inc_recv
    inc qword [rdi + CHAN_NSEND]
    jmp .done
.inc_recv:
    inc qword [rdi + CHAN_NRECV]
.done:
    leave
    ret
END_FUNC xxch_end_add

;; ============================================================================
;; xxch_end_close(rdi = Channel*, rsi = ChanEnd*, edx = send) -> void
;; Closes end if currently open, decrementing numsendopen / numrecvopen.
;; ============================================================================
DEF_FUNC_LOCAL xxch_end_close
    cmp dword [rsi + CEND_OPEN], 0
    je .done
    mov dword [rsi + CEND_OPEN], 0
    test edx, edx
    jz .dec_recv
    dec qword [rdi + CHAN_NSEND]
    leave
    ret
.dec_recv:
    dec qword [rdi + CHAN_NRECV]
.done:
    leave
    ret
END_FUNC xxch_end_close

;; ============================================================================
;; xxch_ends_is_open(rdi = Channel*) -> eax = 1 or 0
;; ============================================================================
DEF_FUNC_LOCAL xxch_ends_is_open
    cmp qword [rdi + CHAN_NSEND], 0
    jne .yes
    cmp qword [rdi + CHAN_NRECV], 0
    jne .yes
    cmp qword [rdi + CHAN_SEND_END], 0
    jne .no
    cmp qword [rdi + CHAN_RECV_END], 0
    jne .no
.yes:
    mov eax, 1
    leave
    ret
.no:
    xor eax, eax
    leave
    ret
END_FUNC xxch_ends_is_open

;; ============================================================================
;; xxch_ends_associate(rdi = Channel*, rsi = interp_id, edx = send) -> eax
;; Returns CH_OK, CH_ERR_CLOSED, or CH_ERR_OOM.
;; ============================================================================
XAS_PREV  equ 8
XAS_CH    equ 16
XAS_ID    equ 24
XAS_SEND  equ 32
XAS_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL xxch_ends_associate, XAS_FRAME
    mov [rbp - XAS_CH], rdi
    mov [rbp - XAS_ID], rsi
    mov [rbp - XAS_SEND], edx

    test edx, edx
    jz .use_recv
    mov rdi, [rdi + CHAN_SEND_END]
    jmp .find
.use_recv:
    mov rdi, [rdi + CHAN_RECV_END]
.find:
    lea rdx, [rbp - XAS_PREV]
    call xxch_end_find
    test rax, rax
    jz .add
    cmp dword [rax + CEND_OPEN], 0
    je .closed
    xor eax, eax
    leave
    ret
.add:
    mov rdi, [rbp - XAS_CH]
    mov rsi, [rbp - XAS_PREV]
    mov rdx, [rbp - XAS_ID]
    mov ecx, [rbp - XAS_SEND]
    call xxch_end_add
    test rax, rax
    jz .oom
    xor eax, eax
    leave
    ret
.closed:
    mov eax, CH_ERR_CLOSED
    leave
    ret
.oom:
    mov eax, CH_ERR_OOM
    leave
    ret
END_FUNC xxch_ends_associate

;; ============================================================================
;; xxch_ends_close_interp(rdi = Channel*, rsi = interp_id, edx = which) -> eax
;; which: >0 send only, <0 recv only, 0 both.  Returns CH_OK or CH_ERR_OOM.
;; ============================================================================
XCI_PREV  equ 8
XCI_CH    equ 16
XCI_ID    equ 24
XCI_WHICH equ 32
XCI_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL xxch_ends_close_interp, XCI_FRAME
    mov [rbp - XCI_CH], rdi
    mov [rbp - XCI_ID], rsi
    mov [rbp - XCI_WHICH], edx

    test edx, edx
    jl .do_recv
    ; send/both
    mov rdi, [rdi + CHAN_SEND_END]
    lea rdx, [rbp - XCI_PREV]
    call xxch_end_find
    test rax, rax
    jnz .close_send
    mov rdi, [rbp - XCI_CH]
    mov rsi, [rbp - XCI_PREV]
    mov rdx, [rbp - XCI_ID]
    mov ecx, 1
    call xxch_end_add
    test rax, rax
    jz .oom
.close_send:
    mov rdi, [rbp - XCI_CH]
    mov rsi, rax
    mov edx, 1
    call xxch_end_close

.do_recv:
    cmp dword [rbp - XCI_WHICH], 0
    jg .ok
    mov rdi, [rbp - XCI_CH]
    mov rdi, [rdi + CHAN_RECV_END]
    mov rsi, [rbp - XCI_ID]
    lea rdx, [rbp - XCI_PREV]
    call xxch_end_find
    test rax, rax
    jnz .close_recv
    mov rdi, [rbp - XCI_CH]
    mov rsi, [rbp - XCI_PREV]
    mov rdx, [rbp - XCI_ID]
    xor ecx, ecx
    call xxch_end_add
    test rax, rax
    jz .oom
.close_recv:
    mov rdi, [rbp - XCI_CH]
    mov rsi, rax
    xor edx, edx
    call xxch_end_close
.ok:
    xor eax, eax
    leave
    ret
.oom:
    mov eax, CH_ERR_OOM
    leave
    ret
END_FUNC xxch_ends_close_interp

;; ============================================================================
;; xxch_chan_free(rdi = Channel*) -> void
;; Frees queue items (+ XIDs), send/recv end lists, and the Channel struct.
;; ============================================================================
DEF_FUNC_LOCAL xxch_chan_free, 16 ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    test rbx, rbx
    jz .done

    ; Free queue items
    mov r12, [rbx + CHAN_FIRST]
.q_loop:
    test r12, r12
    jz .q_done
    mov rdi, [r12 + CITEM_XID]
    test rdi, rdi
    jz .q_free_item
    call xid_free
.q_free_item:
    mov rdi, r12
    mov r12, [r12 + CITEM_NEXT]
    call ap_free
    jmp .q_loop
.q_done:

    ; Free send ends
    mov r12, [rbx + CHAN_SEND_END]
.s_loop:
    test r12, r12
    jz .s_done
    mov rdi, r12
    mov r12, [r12 + CEND_NEXT]
    call ap_free
    jmp .s_loop
.s_done:

    ; Free recv ends
    mov r12, [rbx + CHAN_RECV_END]
.r_loop:
    test r12, r12
    jz .r_done
    mov rdi, r12
    mov r12, [r12 + CEND_NEXT]
    call ap_free
    jmp .r_loop
.r_done:

    mov rdi, rbx
    call ap_free
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_chan_free

;; ============================================================================
;; xxch_chan_new() -> rax = Channel* or 0
;; ============================================================================
DEF_FUNC_LOCAL xxch_chan_new, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov edi, CHAN_SIZE
    call ap_malloc
    test rax, rax
    jz .done
    mov rbx, rax
    mov rdi, rax
    xor esi, esi
    mov edx, CHAN_SIZE
    call ap_memset
    mov dword [rbx + CHAN_OPEN], 1
    mov rax, rbx
.done:
    pop rbx
    leave
    ret
END_FUNC xxch_chan_new

;; ============================================================================
;; xxch_drop_interpreter(rdi = interp_id) -> void
;; Called when a subinterpreter is destroyed: removes queued items sent by it,
;; closes its send/recv associations, and updates chan->open on all channels.
;; ============================================================================
DEF_FUNC xxch_drop_interpreter, 24 ; + 3 pushes = 48, 16-aligned
    push rbx
    push r12
    push r13
    mov r12, rdi                ; interp_id

    RT_LOCK_GATED xxch_lock
    mov rbx, [rel xxch_head]
.ref_loop:
    test rbx, rbx
    jz .unlock
    mov r13, [rbx + CREF_CHAN]
    test r13, r13
    jz .ref_next

    ; Drop queued items owned by this interpreter.
    xor r8d, r8d                ; prev = NULL
    mov r9, [r13 + CHAN_FIRST]
.q_loop:
    test r9, r9
    jz .q_done
    mov r10, [r9 + CITEM_NEXT]
    cmp [r9 + CITEM_INTERP], r12
    jne .q_keep
    ; unlink r9
    test r8, r8
    jnz .q_unlink_mid
    mov [r13 + CHAN_FIRST], r10
    jmp .q_chk_last
.q_unlink_mid:
    mov [r8 + CITEM_NEXT], r10
.q_chk_last:
    cmp [r13 + CHAN_LAST], r9
    jne .q_free_node
    mov [r13 + CHAN_LAST], r8
.q_free_node:
    dec qword [r13 + CHAN_COUNT]
    push r8
    push r10
    mov rdi, [r9 + CITEM_XID]
    test rdi, rdi
    jz .q_free_only
    push r9
    sub rsp, 8
    call xid_free
    add rsp, 8
    pop r9
.q_free_only:
    mov rdi, r9
    call ap_free
    pop r10
    pop r8
    mov r9, r10
    jmp .q_loop
.q_keep:
    mov r8, r9
    mov r9, r10
    jmp .q_loop
.q_done:

    ; Drop interpreter from send and recv ends.
    mov rdi, [r13 + CHAN_SEND_END]
    mov rsi, r12
    xor edx, edx
    call xxch_end_find
    test rax, rax
    jz .drop_recv
    mov rdi, r13
    mov rsi, rax
    mov edx, 1
    call xxch_end_close
.drop_recv:
    mov rdi, [r13 + CHAN_RECV_END]
    mov rsi, r12
    xor edx, edx
    call xxch_end_find
    test rax, rax
    jz .recompute
    mov rdi, r13
    mov rsi, rax
    xor edx, edx
    call xxch_end_close
.recompute:
    mov rdi, r13
    call xxch_ends_is_open
    mov [r13 + CHAN_OPEN], eax

.ref_next:
    mov rbx, [rbx + CREF_NEXT]
    jmp .ref_loop
.unlock:
    RT_UNLOCK_GATED xxch_lock
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_drop_interpreter

;; ============================================================================
;; xxch_cid_new(rdi = id, rsi = end, rdx = force, rcx = resolve)
;;   -> rax = owned ChannelID* or 0
;; Fails: 0
;; ============================================================================
XCN_ID    equ 8
XCN_END   equ 16
XCN_FORCE equ 24
XCN_RES   equ 32
XCN_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL xxch_cid_new, XCN_FRAME
    push rbx
    mov [rbp - XCN_ID], rdi
    mov [rbp - XCN_END], rsi
    mov [rbp - XCN_FORCE], rdx
    mov [rbp - XCN_RES], rcx

    ; Increment ref->objcount under xxch_lock (or fail if unforced & missing).
    RT_LOCK_GATED xxch_lock
    mov rdi, [rbp - XCN_ID]
    xor esi, esi
    call xxch_ref_find_locked
    test rax, rax
    jz .not_found
    inc qword [rax + CREF_OBJCOUNT]
    RT_UNLOCK_GATED xxch_lock
    jmp .alloc
.not_found:
    RT_UNLOCK_GATED xxch_lock
    cmp qword [rbp - XCN_FORCE], 0
    jne .alloc
    mov edi, CH_ERR_NOTFOUND
    mov rsi, [rbp - XCN_ID]
    call xxch_raise_err
    jmp .done
.alloc:
    mov edi, CID_SIZE
    lea rsi, [rel xxch_channelid_type]
    call gc_alloc
    test rax, rax
    jz .oom
    mov rbx, rax
    mov rax, [rbp - XCN_ID]
    mov [rbx + CID_ID], rax
    mov rax, [rbp - XCN_END]
    mov [rbx + CID_END], rax
    mov rax, [rbp - XCN_RES]
    mov [rbx + CID_RESOLVE], rax
    mov rdi, rbx
    call gc_track
    mov rax, rbx
    jmp .done
.oom:
    mov edi, CH_ERR_OOM
    xor esi, esi
    call xxch_raise_err
.done:
    pop rbx
    leave
    ret
END_FUNC xxch_cid_new

;; ============================================================================
;; xxch_cid_make(rdi = id, rsi = end) -> rax = owned ChannelID* or 0
;; Fails: 0
;; Exported for xid_restore in xxsubinterpreters.asm.
;; ============================================================================
DEF_FUNC xxch_cid_make
    xor edx, edx                ; force = 0
    xor ecx, ecx                ; resolve = 0
    leave
    jmp xxch_cid_new
END_FUNC xxch_cid_make

;; ============================================================================
;; _xxinterpchannels.create() -> ChannelID
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL xxch_create, 16  ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    test rsi, rsi
    jnz .nargs

    call xxch_chan_new
    test rax, rax
    jz .oom
    mov rbx, rax

    mov edi, CREF_SIZE
    call ap_malloc
    test rax, rax
    jz .oom_chan
    mov r12, rax

    RT_LOCK_GATED xxch_lock
    mov rax, [rel xxch_next_id]
    inc qword [rel xxch_next_id]
    mov [r12 + CREF_ID], rax
    mov [r12 + CREF_CHAN], rbx
    mov qword [r12 + CREF_OBJCOUNT], 0
    mov rcx, [rel xxch_head]
    mov [r12 + CREF_NEXT], rcx
    mov [rel xxch_head], r12
    inc qword [rel xxch_numopen]
    mov rbx, rax                ; save cid
    RT_UNLOCK_GATED xxch_lock

    mov rdi, rbx
    xor esi, esi                ; CH_BOTH
    xor edx, edx                ; force = 0
    xor ecx, ecx                ; resolve = 0
    call xxch_cid_new           ; err: returned directly
    pop r12
    pop rbx
    leave
    ret
.oom_chan:
    mov rdi, rbx
    call xxch_chan_free
.oom:
    mov edi, CH_ERR_OOM
    xor esi, esi
    call xxch_raise_err
    pop r12
    pop rbx
    leave
    ret
.nargs:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel xxch_msg_noargs]
    call set_exception
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_create

;; ============================================================================
;; _xxinterpchannels.destroy(cid) -> None
;; Fails: 0
;; ============================================================================
XCD_CID   equ 8
XCD_PREV  equ 16
XCD_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL xxch_destroy, XCD_FRAME
    push rbx
    push r12
    mov qword [rbp - XCD_CID], 0
    lea rdx, [rel xxch_destroy_spec]
    lea rcx, [rbp - XCD_CID]
    call clinic_bind
    ERR_M1 .fail

    mov rdi, [rbp - XCD_CID]
    call xxch_parse_cid
    ERR_M1 .fail
    mov rbx, rax                ; cid

    RT_LOCK_GATED xxch_lock
    mov rdi, rbx
    lea rsi, [rbp - XCD_PREV]
    call xxch_ref_find_locked
    test rax, rax
    jz .not_found_unlock
    mov r12, [rax + CREF_CHAN]
    mov rcx, [rax + CREF_NEXT]
    mov rdx, [rbp - XCD_PREV]
    test rdx, rdx
    jnz .unlink_mid
    mov [rel xxch_head], rcx
    jmp .unlink_done
.unlink_mid:
    mov [rdx + CREF_NEXT], rcx
.unlink_done:
    dec qword [rel xxch_numopen]
    mov rdi, rax
    call ap_free
    RT_UNLOCK_GATED xxch_lock

    test r12, r12
    jz .ok
    mov rdi, r12
    call xxch_chan_free
.ok:
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.not_found_unlock:
    RT_UNLOCK_GATED xxch_lock
    mov edi, CH_ERR_NOTFOUND
    mov rsi, rbx
    call xxch_raise_err
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_destroy

;; ============================================================================
;; _xxinterpchannels.list_all() -> list[ChannelID]
;; Fails: 0
;; ============================================================================
XLA_IDS   equ 8
XLA_N     equ 16
XLA_CID   equ 24
XLA_FRAME equ 24                ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL xxch_list_all, XLA_FRAME
    push rbx
    push r12
    push r13
    test rsi, rsi
    jnz .nargs

    mov qword [rbp - XLA_IDS], 0
    mov qword [rbp - XLA_N], 0

    RT_LOCK_GATED xxch_lock
    mov r12, [rel xxch_numopen]
    mov [rbp - XLA_N], r12
    test r12, r12
    jz .snap_done
    mov rdi, r12
    shl rdi, 3
    call ap_malloc
    test rax, rax
    jz .oom_unlock
    mov [rbp - XLA_IDS], rax
    mov rcx, [rel xxch_head]
    xor edx, edx
.snap_loop:
    test rcx, rcx
    jz .snap_done
    cmp rdx, r12
    jae .snap_done
    mov r8, [rcx + CREF_ID]
    mov [rax + rdx*8], r8
    inc rdx
    mov rcx, [rcx + CREF_NEXT]
    jmp .snap_loop
.snap_done:
    RT_UNLOCK_GATED xxch_lock

    mov rdi, r12
    call list_new
    test rax, rax
    jz .fail_free
    mov rbx, rax

    xor r13d, r13d
.loop:
    cmp r13, r12
    jae .done
    mov rax, [rbp - XLA_IDS]
    mov rdi, [rax + r13*8]
    xor esi, esi                ; CH_BOTH
    xor edx, edx                ; force = 0
    xor ecx, ecx                ; resolve = 0
    call xxch_cid_new
    ERR_NULL .fail_list
    mov [rbp - XLA_CID], rax
    mov rdi, rbx
    mov rsi, rax
    call list_append            ; err: fresh list
    mov rdi, [rbp - XLA_CID]
    call obj_decref
    inc r13
    jmp .loop
.done:
    mov rdi, [rbp - XLA_IDS]
    test rdi, rdi
    jz .ret_ok
    call ap_free
.ret_ok:
    mov rax, rbx
    pop r13
    pop r12
    pop rbx
    leave
    ret
.oom_unlock:
    RT_UNLOCK_GATED xxch_lock
    mov edi, CH_ERR_OOM
    xor esi, esi
    call xxch_raise_err
    jmp .fail
.fail_list:
    mov rdi, rbx
    call obj_decref
.fail_free:
    mov rdi, [rbp - XLA_IDS]
    test rdi, rdi
    jz .fail
    call ap_free
    jmp .fail
.nargs:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel xxch_msg_noargs]
    call set_exception
.fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_list_all

;; ============================================================================
;; _xxinterpchannels.list_interpreters(cid, *, send) -> list[InterpreterID]
;; Fails: 0
;; ============================================================================
XLI_ARGS  equ 16                ; 2 clinic slots: cid (-16), send (-8)
XLI_CID   equ 24
XLI_SEND  equ 32
XLI_BUF   equ 40
XLI_CNT   equ 48
XLI_OBJ   equ 56
XLI_FRAME equ 56                ; + 3 pushes = 80, 16-aligned
DEF_FUNC_LOCAL xxch_list_interpreters, XLI_FRAME
    push rbx
    push r12
    push r13
    xor eax, eax
    mov [rbp - XLI_ARGS], rax
    mov [rbp - XLI_ARGS + 8], rax
    mov [rbp - XLI_BUF], rax

    lea rdx, [rel xxch_li_spec]
    lea rcx, [rbp - XLI_ARGS]
    call clinic_bind
    ERR_M1 .fail

    mov rdi, [rbp - XLI_ARGS]
    call xxch_parse_cid
    ERR_M1 .fail
    mov [rbp - XLI_CID], rax

    mov rdi, [rbp - XLI_ARGS + 8]
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - XLI_SEND], eax

    ; Snapshot all alive interpreter IDs before locking xxch_lock.
    call xx_snapshot_interp_ids
    test rax, rax
    jz .oom
    mov [rbp - XLI_BUF], rax
    mov [rbp - XLI_CNT], rdx

    RT_LOCK_GATED xxch_lock
    mov rdi, [rbp - XLI_CID]
    xor esi, esi
    call xxch_ref_find_locked
    test rax, rax
    jz .not_found_unlock
    mov rbx, [rax + CREF_CHAN]
    test rbx, rbx
    jz .closed_unlock
    cmp dword [rbx + CHAN_OPEN], 0
    je .closed_unlock
    cmp dword [rbp - XLI_SEND], 0
    je .scan_ends
    cmp dword [rbx + CHAN_CLOSING], 0
    jne .closed_unlock
.scan_ends:
    ; Filter XLI_BUF in-place: keep only alive interpreters open on this end.
    mov r12, [rbp - XLI_BUF]
    mov r13, [rbp - XLI_CNT]
    xor ecx, ecx                ; read idx
    xor r8d, r8d                ; write idx
.filter_loop:
    cmp rcx, r13
    jae .filter_done
    mov rsi, [r12 + rcx*8]
    push rcx
    push r8
    cmp dword [rbp - XLI_SEND], 0
    jz .pick_recv
    mov rdi, [rbx + CHAN_SEND_END]
    jmp .do_find
.pick_recv:
    mov rdi, [rbx + CHAN_RECV_END]
.do_find:
    xor edx, edx
    call xxch_end_find
    pop r8
    pop rcx
    test rax, rax
    jz .filter_next
    cmp dword [rax + CEND_OPEN], 0
    je .filter_next
    mov r9, [r12 + rcx*8]
    mov [r12 + r8*8], r9
    inc r8
.filter_next:
    inc rcx
    jmp .filter_loop
.filter_done:
    mov [rbp - XLI_CNT], r8
    RT_UNLOCK_GATED xxch_lock

    mov rdi, r8
    call list_new
    test rax, rax
    jz .fail_buf
    mov rbx, rax

    xor r13d, r13d
.build_loop:
    cmp r13, [rbp - XLI_CNT]
    jae .build_done
    mov rax, [rbp - XLI_BUF]
    mov rdi, [rax + r13*8]
    xor esi, esi
    call xx_id_make
    test rax, rax
    jz .fail_list
    mov [rbp - XLI_OBJ], rax
    mov rdi, rbx
    mov rsi, rax
    call list_append            ; err: fresh list
    mov rdi, [rbp - XLI_OBJ]
    call obj_decref
    inc r13
    jmp .build_loop
.build_done:
    mov rdi, [rbp - XLI_BUF]
    call ap_free
    mov rax, rbx
    pop r13
    pop r12
    pop rbx
    leave
    ret

.not_found_unlock:
    RT_UNLOCK_GATED xxch_lock
    mov edi, CH_ERR_NOTFOUND
    mov rsi, [rbp - XLI_CID]
    call xxch_raise_err
    jmp .fail_buf
.closed_unlock:
    RT_UNLOCK_GATED xxch_lock
    mov edi, CH_ERR_CLOSED
    mov rsi, [rbp - XLI_CID]
    call xxch_raise_err
    jmp .fail_buf
.oom:
    mov edi, CH_ERR_OOM
    xor esi, esi
    call xxch_raise_err
    jmp .fail
.fail_list:
    mov rdi, rbx
    call obj_decref
.fail_buf:
    mov rdi, [rbp - XLI_BUF]
    test rdi, rdi
    jz .fail
    call ap_free
.fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_list_interpreters

;; ============================================================================
;; _xxinterpchannels.send(cid, obj) -> None
;; Fails: 0
;; ============================================================================
XS_ARGS  equ 16                 ; cid (-16), obj (-8)
XS_CID   equ 24
XS_FRAME equ 24                 ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL xxch_send, XS_FRAME
    push rbx
    push r12
    push r13
    xor eax, eax
    mov [rbp - XS_ARGS], rax
    mov [rbp - XS_ARGS + 8], rax

    lea rdx, [rel xxch_send_spec]
    lea rcx, [rbp - XS_ARGS]
    call clinic_bind
    ERR_M1 .fail

    mov rdi, [rbp - XS_ARGS]
    call xxch_parse_cid
    ERR_M1 .fail
    mov [rbp - XS_CID], rax

    ; Pre-check channel existence/open before encoding obj (matches CPython).
    RT_LOCK_GATED xxch_lock
    mov rdi, [rbp - XS_CID]
    xor esi, esi
    call xxch_ref_find_locked
    test rax, rax
    jz .not_found_unlock
    mov rbx, [rax + CREF_CHAN]
    test rbx, rbx
    jz .closed_unlock
    cmp dword [rbx + CHAN_OPEN], 0
    je .closed_unlock
    cmp dword [rbx + CHAN_CLOSING], 0
    jne .closed_unlock
    RT_UNLOCK_GATED xxch_lock

    ; Encode obj to cross-interpreter data while unlocked.
    mov rdi, [rbp - XS_ARGS + 8]
    call xid_encode
    ERR_NULL .fail
    mov r12, rax                ; r12 = CrossInterpData*

    INTERP_GET r13, id          ; sender interp id

    ; Re-verify channel state, associate sender, and push item under xxch_lock.
    RT_LOCK_GATED xxch_lock
    mov rdi, [rbp - XS_CID]
    xor esi, esi
    call xxch_ref_find_locked
    test rax, rax
    jz .err_nf_xid
    mov rbx, [rax + CREF_CHAN]
    test rbx, rbx
    jz .err_cl_xid
    cmp dword [rbx + CHAN_OPEN], 0
    je .err_cl_xid
    cmp dword [rbx + CHAN_CLOSING], 0
    jne .err_cl_xid

    mov rdi, rbx
    mov rsi, r13
    mov edx, 1                  ; send
    call xxch_ends_associate
    test eax, eax
    jnz .err_code_xid

    mov edi, CITEM_SIZE
    call ap_malloc
    test rax, rax
    jz .err_oom_xid
    mov qword [rax + CITEM_NEXT], 0
    mov [rax + CITEM_XID], r12
    mov [rax + CITEM_INTERP], r13

    inc qword [rbx + CHAN_COUNT]
    mov rcx, [rbx + CHAN_LAST]
    test rcx, rcx
    jnz .push_tail
    mov [rbx + CHAN_FIRST], rax
    mov [rbx + CHAN_LAST], rax
    jmp .push_done
.push_tail:
    mov [rcx + CITEM_NEXT], rax
    mov [rbx + CHAN_LAST], rax
.push_done:
    RT_UNLOCK_GATED xxch_lock
    RET_NONE
    pop r13
    pop r12
    pop rbx
    leave
    ret

.not_found_unlock:
    RT_UNLOCK_GATED xxch_lock
    mov edi, CH_ERR_NOTFOUND
    mov rsi, [rbp - XS_CID]
    call xxch_raise_err
    jmp .fail
.closed_unlock:
    RT_UNLOCK_GATED xxch_lock
    mov edi, CH_ERR_CLOSED
    mov rsi, [rbp - XS_CID]
    call xxch_raise_err
    jmp .fail
.err_nf_xid:
    mov eax, CH_ERR_NOTFOUND
    jmp .err_code_xid
.err_cl_xid:
    mov eax, CH_ERR_CLOSED
    jmp .err_code_xid
.err_oom_xid:
    mov eax, CH_ERR_OOM
.err_code_xid:
    mov ebx, eax
    RT_UNLOCK_GATED xxch_lock
    mov rdi, r12
    call xid_free
    mov edi, ebx
    mov rsi, [rbp - XS_CID]
    call xxch_raise_err
.fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_send

;; ============================================================================
;; _xxinterpchannels.recv(cid, default=...) -> obj
;; Fails: 0
;; Non-blocking: raises ChannelEmptyError if empty and no default provided.
;; ============================================================================
XR_ARGS  equ 16                 ; cid (-16), default (-8)
XR_CID   equ 24
XR_FRAME equ 24                 ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL xxch_recv, XR_FRAME
    push rbx
    push r12
    push r13
    xor eax, eax
    mov [rbp - XR_ARGS], rax
    mov [rbp - XR_ARGS + 8], rax

    lea rdx, [rel xxch_recv_spec]
    lea rcx, [rbp - XR_ARGS]
    call clinic_bind
    ERR_M1 .fail

    mov rdi, [rbp - XR_ARGS]
    call xxch_parse_cid
    ERR_M1 .fail
    mov [rbp - XR_CID], rax

    INTERP_GET r13, id          ; receiver interp id
    xor r12d, r12d              ; popped XID* (or 0 if empty)

    RT_LOCK_GATED xxch_lock
    mov rdi, [rbp - XR_CID]
    xor esi, esi
    call xxch_ref_find_locked
    test rax, rax
    jz .not_found_unlock
    mov rbx, rax                ; rbx = ChannelRef*
    mov rdi, [rbx + CREF_CHAN]
    test rdi, rdi
    jz .closed_unlock
    cmp dword [rdi + CHAN_OPEN], 0
    je .closed_unlock

    ; Associate current interpreter with recv end.
    mov rsi, r13
    xor edx, edx                ; recv
    call xxch_ends_associate
    test eax, eax
    jnz .err_unlock

    mov rdi, [rbx + CREF_CHAN]
    mov rax, [rdi + CHAN_FIRST]
    test rax, rax
    jz .queue_empty

    ; Pop front item.
    mov rcx, [rax + CITEM_NEXT]
    mov [rdi + CHAN_FIRST], rcx
    test rcx, rcx
    jnz .pop_keep_last
    mov qword [rdi + CHAN_LAST], 0
.pop_keep_last:
    dec qword [rdi + CHAN_COUNT]
    mov r12, [rax + CITEM_XID]
    push rdi
    sub rsp, 8
    mov rdi, rax
    call ap_free
    add rsp, 8
    pop rdi

    ; If send end was closed while non-empty and queue is now empty, finish closing.
    xor r13d, r13d              ; channel to free after unlock (0 if still open)
    cmp qword [rdi + CHAN_COUNT], 0
    jne .unlock_restore
    cmp dword [rdi + CHAN_CLOSING], 0
    je .unlock_restore
    mov r13, rdi
    mov qword [rbx + CREF_CHAN], 0
.unlock_restore:
    RT_UNLOCK_GATED xxch_lock
    test r13, r13
    jz .do_restore
    mov rdi, r13
    call xxch_chan_free
.do_restore:

    ; Restore XID to a fresh Python value and free the XID.
    mov rdi, r12
    call xid_restore            ; err: freed below and returned directly
    mov rbx, rax
    mov rdi, r12
    call xid_free
    mov rax, rbx
    pop r13
    pop r12
    pop rbx
    leave
    ret

.queue_empty:
    xor r13d, r13d
    cmp dword [rdi + CHAN_CLOSING], 0
    je .empty_unlock
    mov r13, rdi
    mov qword [rbx + CREF_CHAN], 0
.empty_unlock:
    RT_UNLOCK_GATED xxch_lock
    test r13, r13
    jz .empty_ret
    mov rdi, r13
    call xxch_chan_free
.empty_ret:
    mov rax, [rbp - XR_ARGS + 8]
    test rax, rax
    jz .raise_empty
    INCREF_V rax, rcx
    pop r13
    pop r12
    pop rbx
    leave
    ret
.raise_empty:
    mov edi, CH_ERR_EMPTY
    mov rsi, [rbp - XR_CID]
    call xxch_raise_err
    jmp .fail

.not_found_unlock:
    mov eax, CH_ERR_NOTFOUND
    jmp .err_unlock
.closed_unlock:
    mov eax, CH_ERR_CLOSED
.err_unlock:
    mov ebx, eax
    RT_UNLOCK_GATED xxch_lock
    mov edi, ebx
    mov rsi, [rbp - XR_CID]
    call xxch_raise_err
.fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_recv

;; ============================================================================
;; _xxinterpchannels.close(cid, *, send=None, recv=None, force=False) -> None
;; Fails: 0
;; ============================================================================
XCL_ARGS  equ 32                ; cid (-32), send (-24), recv (-16), force (-8)
XCL_CID   equ 40
XCL_END   equ 48
XCL_FORCE equ 56
XCL_FRAME equ 56                ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL xxch_close, XCL_FRAME
    push rbx
    xor eax, eax
    mov [rbp - XCL_ARGS], rax
    mov [rbp - XCL_ARGS + 8], rax
    mov [rbp - XCL_ARGS + 16], rax
    mov [rbp - XCL_ARGS + 24], rax

    lea rdx, [rel xxch_close_spec]
    lea rcx, [rbp - XCL_ARGS]
    call clinic_bind
    ERR_M1 .fail

    mov rdi, [rbp - XCL_ARGS]
    call xxch_parse_cid
    ERR_M1 .fail
    mov [rbp - XCL_CID], rax

    xor ebx, ebx                ; send_b
    mov rdi, [rbp - XCL_ARGS + 8]
    test rdi, rdi
    jz .chk_recv
    call obj_is_true
    ERR_M1 .fail
    mov ebx, eax
.chk_recv:
    mov [rbp - XCL_END], ebx
    mov rdi, [rbp - XCL_ARGS + 16]
    test rdi, rdi
    jz .chk_force
    call obj_is_true
    ERR_M1 .fail
    sub [rbp - XCL_END], eax    ; end = send_b - recv_b
.chk_force:
    mov dword [rbp - XCL_FORCE], 0
    mov rdi, [rbp - XCL_ARGS + 24]
    test rdi, rdi
    jz .do_close
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - XCL_FORCE], eax

.do_close:
    RT_LOCK_GATED xxch_lock
    mov rdi, [rbp - XCL_CID]
    xor esi, esi
    call xxch_ref_find_locked
    test rax, rax
    jz .nf_unlock
    mov rbx, rax                ; ChannelRef*
    mov rdi, [rbx + CREF_CHAN]
    test rdi, rdi
    jz .cl_unlock
    cmp dword [rdi + CHAN_OPEN], 0
    je .cl_unlock

    cmp dword [rbp - XCL_FORCE], 0
    jne .close_now

    ; Unforced: if send-only and already closing -> ChannelClosedError.
    cmp dword [rbp - XCL_END], CH_SEND
    jne .chk_empty
    cmp dword [rdi + CHAN_CLOSING], 0
    jne .cl_unlock
.chk_empty:
    cmp qword [rdi + CHAN_COUNT], 0
    je .close_now
    ; Non-empty & unforced: send-only enters closing state; recv/both -> NotEmptyError.
    cmp dword [rbp - XCL_END], CH_SEND
    jne .ne_unlock
    mov dword [rdi + CHAN_CLOSING], 1
    RT_UNLOCK_GATED xxch_lock
    RET_NONE
    pop rbx
    leave
    ret

.close_now:
    mov qword [rbx + CREF_CHAN], 0
    RT_UNLOCK_GATED xxch_lock
    call xxch_chan_free
    RET_NONE
    pop rbx
    leave
    ret

.nf_unlock:
    mov eax, CH_ERR_NOTFOUND
    jmp .err_unlock
.cl_unlock:
    mov eax, CH_ERR_CLOSED
    jmp .err_unlock
.ne_unlock:
    mov eax, CH_ERR_NOTEMPTY
.err_unlock:
    mov ebx, eax
    RT_UNLOCK_GATED xxch_lock
    mov edi, ebx
    mov rsi, [rbp - XCL_CID]
    call xxch_raise_err
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC xxch_close

;; ============================================================================
;; _xxinterpchannels.release(cid, *, send=None, recv=None, force=True) -> None
;; Fails: 0
;; ============================================================================
XRL_ARGS  equ 32                ; cid (-32), send (-24), recv (-16), force (-8)
XRL_CID   equ 40
XRL_SEND  equ 48
XRL_RECV  equ 56
XRL_FRAME equ 56                ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL xxch_release, XRL_FRAME
    push rbx
    xor eax, eax
    mov [rbp - XRL_ARGS], rax
    mov [rbp - XRL_ARGS + 8], rax
    mov [rbp - XRL_ARGS + 16], rax
    mov [rbp - XRL_ARGS + 24], rax

    lea rdx, [rel xxch_release_spec]
    lea rcx, [rbp - XRL_ARGS]
    call clinic_bind
    ERR_M1 .fail

    mov rdi, [rbp - XRL_ARGS]
    call xxch_parse_cid
    ERR_M1 .fail
    mov [rbp - XRL_CID], rax

    mov dword [rbp - XRL_SEND], 0
    mov rdi, [rbp - XRL_ARGS + 8]
    test rdi, rdi
    jz .chk_recv
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - XRL_SEND], eax
.chk_recv:
    mov dword [rbp - XRL_RECV], 0
    mov rdi, [rbp - XRL_ARGS + 16]
    test rdi, rdi
    jz .chk_force
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - XRL_RECV], eax
.chk_force:
    mov rdi, [rbp - XRL_ARGS + 24]
    test rdi, rdi
    jz .chk_default_ends
    call obj_is_true
    ERR_M1 .fail
.chk_default_ends:
    mov eax, [rbp - XRL_SEND]
    or eax, [rbp - XRL_RECV]
    jnz .have_ends
    mov dword [rbp - XRL_SEND], 1
    mov dword [rbp - XRL_RECV], 1
.have_ends:
    mov ebx, [rbp - XRL_SEND]
    sub ebx, [rbp - XRL_RECV]   ; which = send - recv

    RT_LOCK_GATED xxch_lock
    mov rdi, [rbp - XRL_CID]
    xor esi, esi
    call xxch_ref_find_locked
    test rax, rax
    jz .nf_unlock
    mov rdi, [rax + CREF_CHAN]
    test rdi, rdi
    jz .cl_unlock
    cmp dword [rdi + CHAN_OPEN], 0
    je .cl_unlock

    push rdi
    sub rsp, 8
    INTERP_GET rsi, id
    mov edx, ebx
    call xxch_ends_close_interp
    add rsp, 8
    pop rdi
    test eax, eax
    jnz .oom_unlock

    push rdi
    sub rsp, 8
    call xxch_ends_is_open
    add rsp, 8
    pop rdi
    mov [rdi + CHAN_OPEN], eax
    RT_UNLOCK_GATED xxch_lock
    RET_NONE
    pop rbx
    leave
    ret

.nf_unlock:
    mov eax, CH_ERR_NOTFOUND
    jmp .err_unlock
.cl_unlock:
    mov eax, CH_ERR_CLOSED
    jmp .err_unlock
.oom_unlock:
    mov eax, CH_ERR_OOM
.err_unlock:
    mov ebx, eax
    RT_UNLOCK_GATED xxch_lock
    mov edi, ebx
    mov rsi, [rbp - XRL_CID]
    call xxch_raise_err
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC xxch_release

;; ============================================================================
;; _xxinterpchannels._channel_id(id, *, send=None, recv=None, force=False,
;;                               _resolve=False) -> ChannelID
;; Fails: 0
;; ============================================================================
XCI2_ARGS  equ 40               ; 5 clinic slots: -40,-32,-24,-16,-8
XCI2_CID   equ 48
XCI2_SEND  equ 56               ; -1 unset, 0 False, 1 True
XCI2_RECV  equ 64               ; -1 unset, 0 False, 1 True
XCI2_FORCE equ 72
XCI2_RES   equ 80
XCI2_FRAME equ 80               ; + 0 pushes = 80, 16-aligned
DEF_FUNC_LOCAL xxch_channel_id, XCI2_FRAME
    xor eax, eax
    mov [rbp - XCI2_ARGS], rax
    mov [rbp - XCI2_ARGS + 8], rax
    mov [rbp - XCI2_ARGS + 16], rax
    mov [rbp - XCI2_ARGS + 24], rax
    mov [rbp - XCI2_ARGS + 32], rax

    lea rdx, [rel xxch_cid_spec]
    lea rcx, [rbp - XCI2_ARGS]
    call clinic_bind
    ERR_M1 .fail

    mov rdi, [rbp - XCI2_ARGS]
    call xxch_parse_cid
    ERR_M1 .fail
    mov [rbp - XCI2_CID], rax

    mov qword [rbp - XCI2_SEND], -1
    mov rdi, [rbp - XCI2_ARGS + 8]
    test rdi, rdi
    jz .chk_recv
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - XCI2_SEND], rax
.chk_recv:
    mov qword [rbp - XCI2_RECV], -1
    mov rdi, [rbp - XCI2_ARGS + 16]
    test rdi, rdi
    jz .chk_force
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - XCI2_RECV], rax
.chk_force:
    mov qword [rbp - XCI2_FORCE], 0
    mov rdi, [rbp - XCI2_ARGS + 24]
    test rdi, rdi
    jz .chk_res
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - XCI2_FORCE], rax
.chk_res:
    mov qword [rbp - XCI2_RES], 0
    mov rdi, [rbp - XCI2_ARGS + 32]
    test rdi, rdi
    jz .compute_end
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - XCI2_RES], rax

.compute_end:
    ; send == 0 && recv == 0 -> ValueError
    cmp qword [rbp - XCI2_SEND], 0
    jne .not_both_false
    cmp qword [rbp - XCI2_RECV], 0
    je .bad_end
.not_both_false:
    xor esi, esi                ; CH_BOTH
    cmp qword [rbp - XCI2_SEND], 1
    jne .chk_recv_only
    cmp qword [rbp - XCI2_RECV], 1
    je .make
    mov esi, CH_SEND
    jmp .make
.chk_recv_only:
    cmp qword [rbp - XCI2_RECV], 1
    jne .make
    mov rsi, CH_RECV
.make:
    mov rdi, [rbp - XCI2_CID]
    mov rdx, [rbp - XCI2_FORCE]
    mov rcx, [rbp - XCI2_RES]
    call xxch_cid_new           ; err: returned directly
    leave
    ret
.bad_end:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel xxch_msg_both_false]
    call set_exception
.fail:
    RET_NULL
    leave
    ret
END_FUNC xxch_channel_id

;; ============================================================================
;; ChannelID type methods
;; ============================================================================

;; ============================================================================
;; xxch_ref_incref(rdi = cid) -> void
;; Increment CREF_OBJCOUNT for cid (e.g. while a ChannelID is held in an XID).
;; ============================================================================
global xxch_ref_incref
DEF_FUNC xxch_ref_incref, 8     ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    RT_LOCK_GATED xxch_lock
    mov rdi, rbx
    xor esi, esi
    call xxch_ref_find_locked
    test rax, rax
    jz .unlock
    inc qword [rax + CREF_OBJCOUNT]
.unlock:
    RT_UNLOCK_GATED xxch_lock
    pop rbx
    leave
    ret
END_FUNC xxch_ref_incref

;; ============================================================================
;; xxch_ref_decref(rdi = cid) -> void
;; Decrement CREF_OBJCOUNT for cid; destroy channel when objcount reaches 0.
;; ============================================================================
CIDD_PREV  equ 8
CIDD_FRAME equ 16               ; + 2 pushes = 32, 16-aligned
global xxch_ref_decref
DEF_FUNC xxch_ref_decref, CIDD_FRAME
    push rbx
    push r12
    mov rbx, rdi
    xor r12d, r12d
    RT_LOCK_GATED xxch_lock
    mov rdi, rbx
    lea rsi, [rbp - CIDD_PREV]
    call xxch_ref_find_locked
    test rax, rax
    jz .unlock
    dec qword [rax + CREF_OBJCOUNT]
    jnz .unlock
    mov r12, [rax + CREF_CHAN]
    mov rcx, [rax + CREF_NEXT]
    mov rdx, [rbp - CIDD_PREV]
    test rdx, rdx
    jnz .unlink_mid
    mov [rel xxch_head], rcx
    jmp .unlink_done
.unlink_mid:
    mov [rdx + CREF_NEXT], rcx
.unlink_done:
    dec qword [rel xxch_numopen]
    mov rdi, rax
    call ap_free
.unlock:
    RT_UNLOCK_GATED xxch_lock

    test r12, r12
    jz .done
    mov rdi, r12
    call xxch_chan_free
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_ref_decref

;; cid_dealloc(rdi = ChannelID*) -> void
DEF_FUNC_LOCAL cid_dealloc, 16  ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    mov rbx, [rdi + CID_ID]
    mov r12, rdi

    mov rdi, r12
    call gc_untrack
    mov rdi, r12
    call gc_dealloc

    mov rdi, rbx
    call xxch_ref_decref
    pop r12
    pop rbx
    leave
    ret
END_FUNC cid_dealloc

;; cid_digits(rdi = ChannelID*) -> rax = ap_malloc'd decimal C string
DEF_FUNC_LOCAL cid_digits
    mov rdi, [rdi + CID_ID]
    call val_from_i64
    mov rdi, rax
    mov esi, 10
    xor edx, edx
    call int_base_str
    leave
    ret
END_FUNC cid_digits

;; cid_str(rdi = ChannelID*) -> rax = owned PyStrObject*
DEF_FUNC_LOCAL cid_str, 16      ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    call cid_digits
    mov r12, rax
    mov rdi, rax
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, r12
    call ap_free
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC cid_str

;; cid_repr(rdi = ChannelID*) -> rax = owned PyStrObject*
CR_END   equ 8
CR_PRE   equ 16
CR_TMP   equ 24
CR_FRAME equ 24                 ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL cid_repr, CR_FRAME
    push rbx
    push r12
    push r13
    mov rax, [rdi + CID_END]
    mov [rbp - CR_END], rax
    call cid_digits
    mov r12, rax                ; decimal C string

    CSTRING rdi, "ChannelID("
    call str_from_cstr_heap
    mov [rbp - CR_PRE], rax
    mov rdi, r12
    call str_from_cstr_heap
    mov [rbp - CR_TMP], rax
    mov rdi, r12
    call ap_free

    mov rdi, [rbp - CR_PRE]
    mov rsi, [rbp - CR_TMP]
    call str_concat             ; err: fresh strings
    mov rbx, rax
    mov rdi, [rbp - CR_PRE]
    call obj_decref
    mov rdi, [rbp - CR_TMP]
    call obj_decref

    mov rax, [rbp - CR_END]
    cmp rax, CH_SEND
    je .sfx_send
    cmp rax, CH_RECV
    je .sfx_recv
    CSTRING rdi, ")"
    jmp .sfx_cat
.sfx_send:
    CSTRING rdi, ", send=True)"
    jmp .sfx_cat
.sfx_recv:
    CSTRING rdi, ", recv=True)"
.sfx_cat:
    call str_from_cstr_heap
    mov [rbp - CR_TMP], rax
    mov rdi, rbx
    mov rsi, rax
    call str_concat             ; err: fresh strings
    mov r13, rax
    mov rdi, rbx
    call obj_decref
    mov rdi, [rbp - CR_TMP]
    call obj_decref
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cid_repr

;; cid_hash(rdi = ChannelID*) -> rax = hash
DEF_FUNC_LOCAL cid_hash
    mov rdi, [rdi + CID_ID]
    call val_from_i64
    mov rdi, rax
    call obj_hash               ; err: int hash never fails
    leave
    ret
END_FUNC cid_hash

;; cid_int(rdi = ChannelID*) -> rax = int Value
DEF_FUNC_BARE_LOCAL cid_int
    mov rdi, [rdi + CID_ID]
    jmp val_from_i64
END_FUNC cid_int

;; cid_dunder_int(rdi = args, rsi = nargs, rdx = builtin) -> rax = int Value
DEF_FUNC_BARE_LOCAL cid_dunder_int ; lint: not-a-method
    test rsi, rsi
    jz .bound
    mov rdi, [rdi]
    jmp .have
.bound:
    mov rdi, [rdx + PyBuiltinObject.func_self]
.have:
    jmp cid_int
END_FUNC cid_dunder_int

;; cid_richcompare(rdi = self, rsi = other, rdx = op) -> rax = bool or 0
CRC_SELF  equ 8
CRC_OTHER equ 16
CRC_OP    equ 24
CRC_FRAME equ 24                ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL cid_richcompare, CRC_FRAME
    push rbx
    push r12
    push r13
    ; ChannelID only supports == and != (matches CPython 3.12).
    cmp edx, PY_EQ
    je .op_ok
    cmp edx, PY_NE
    jne .notimpl
.op_ok:
    mov [rbp - CRC_SELF], rdi
    mov [rbp - CRC_OTHER], rsi
    mov [rbp - CRC_OP], edx
    mov rbx, [rdi + CID_ID]
    mov r12, [rdi + CID_END]

    V_IS_INT rsi, rax
    jae .cmp_int
    V_IS_FLOAT rsi, rax
    jb .cmp_float
    V_TEST_PTR rsi, rax
    ja .notimpl

    mov rax, [rsi + PyObject.ob_type]
    IS_TYPE rax, xxch_channelid_type
    je .cmp_cid
    IS_TYPE rax, float_type
    je .cmp_float
    IS_TYPE rax, int_type
    je .cmp_int
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_INT_SUBCLASS
    jnz .cmp_int
    jmp .notimpl

.cmp_cid:
    xor r13d, r13d
    cmp rbx, [rsi + CID_ID]
    jne .finish_eq
    cmp r12, [rsi + CID_END]
    jne .finish_eq
    mov r13d, 1
    jmp .finish_eq

.cmp_int:
    mov rdi, rsi
    call int_fits_i64
    xor r13d, r13d
    test eax, eax
    jz .finish_eq
    mov rdi, [rbp - CRC_OTHER]
    call int_to_i64
    test rax, rax
    js .finish_eq
    cmp rax, rbx
    sete r13b
    jmp .finish_eq

.cmp_float:
    mov rdi, rsi
    call math_to_double         ; err: returns -1 on error
    cmp eax, -1
    je .notimpl_clear
    movsd xmm1, xmm0
    cvtsi2sd xmm0, rbx
    xor r13d, r13d
    ucomisd xmm0, xmm1
    jp .finish_eq
    sete r13b

.finish_eq:
    cmp dword [rbp - CRC_OP], PY_EQ
    je .ret_eq
    xor r13d, 1
.ret_eq:
    test r13d, r13d
    jnz .ret_true
    RET_FALSE
    jmp .done
.ret_true:
    RET_TRUE
    jmp .done

.notimpl_clear:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .notimpl
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.notimpl:
    RET_NULL
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cid_richcompare

;; cid_get_end(rdi = ChannelID*) -> rax = interned str ("both"/"send"/"recv")
DEF_FUNC_LOCAL cid_get_end
    mov rax, [rdi + CID_END]
    cmp rax, CH_SEND
    je .send
    cmp rax, CH_RECV
    je .recv
    lea rdi, [rel xxch_s_both]
    jmp .intern
.send:
    lea rdi, [rel xxch_s_send]
    jmp .intern
.recv:
    lea rdi, [rel xxch_s_recv]
.intern:
    call str_intern_cstr
    leave
    ret
END_FUNC cid_get_end

;; cid_get_send(rdi = ChannelID*) -> rax = ChannelID(id, send=True, force=True)
;; Fails: 0
DEF_FUNC_LOCAL cid_get_send
    mov rcx, [rdi + CID_RESOLVE]
    mov rdi, [rdi + CID_ID]
    mov esi, CH_SEND
    mov edx, 1                  ; force = 1
    call xxch_cid_new           ; err: returned directly
    leave
    ret
END_FUNC cid_get_send

;; cid_get_recv(rdi = ChannelID*) -> rax = ChannelID(id, recv=True, force=True)
;; Fails: 0
DEF_FUNC_LOCAL cid_get_recv
    mov rcx, [rdi + CID_RESOLVE]
    mov rdi, [rdi + CID_ID]
    mov rsi, CH_RECV
    mov edx, 1                  ; force = 1
    call xxch_cid_new           ; err: returned directly
    leave
    ret
END_FUNC cid_get_recv

section .data
align 8
xxch_number_methods:
    times 16 dq 0
    dq cid_int                  ; nb_int
    dq 0                        ; nb_float
    times 2 dq 0
    dq cid_int                  ; nb_index
    times 12 dq 0

align 8
global xxch_channelid_type
xxch_channelid_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL
    dq 0                        ; ob_tid=0
    dq type_type                ; ob_type
    dq xxch_tp_name             ; tp_name
    dq CID_SIZE                 ; tp_basicsize
    dq cid_dealloc              ; tp_dealloc
    dq cid_repr                 ; tp_repr
    dq cid_str                  ; tp_str
    dq cid_hash                 ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq instance_setattr         ; tp_setattr
    dq cid_richcompare          ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq xxch_number_methods      ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0

section .rodata
CLINIC_SPEC xxch_destroy_spec, "destroy", 0, 1, 1, 1, "cid"
CLINIC_SPEC xxch_li_spec, "list_interpreters", 0, 1, 1, 2, "cid", "send"
CLINIC_SPEC xxch_send_spec, "send", 0, 2, 2, 2, "cid", "obj"
CLINIC_SPEC xxch_recv_spec, "recv", 0, 1, 2, 1, "cid", "default"
CLINIC_SPEC xxch_close_spec, "close", 0, 1, 1, 1, "cid", "send", "recv", "force"
CLINIC_SPEC xxch_release_spec, "release", 0, 1, 1, 1, "cid", "send", "recv", "force"
CLINIC_SPEC xxch_cid_spec, "_channel_id", 0, 1, 1, 1, "id", "send", "recv", "force", "_resolve"

section .text

;; ============================================================================
;; xxch_exc_make(rdi = name_cstr, rsi = base_type) -> rax = exception type
;; ============================================================================
XXE_NAME  equ 8
XXE_BASE  equ 16
XXE_VAL   equ 24
XXE_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL xxch_exc_make, XXE_FRAME
    push rbx
    push r12
    mov [rbp - XXE_NAME], rdi
    mov [rbp - XXE_BASE], rsi
    mov edi, 1
    call tuple_new
    mov rbx, rax
    mov rax, [rbx + PyTupleObject.ob_item]
    mov rdi, [rbp - XXE_BASE]
    call obj_incref
    mov [rax], rdi
    call dict_new
    mov r12, rax
    lea rdi, [rel xxch_n_dunder_module]
    lea rsi, [rel xxch_n_module]
    mov rdx, r12
    call core_publish_str
    mov rdi, [rbp - XXE_NAME]
    call str_from_cstr_heap
    mov [rbp - XXE_VAL], rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call type_from_parts
    mov r12, rax
    mov rdi, [rbp - XXE_VAL]
    call obj_decref
    mov rdi, rbx
    call obj_decref
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_exc_make

;; ============================================================================
;; xxinterpchannels_module_create() -> rax = owned module
;; ============================================================================
XXM_8     equ 8
XXM_16    equ 16
XXM_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
DEF_FUNC xxinterpchannels_module_create, XXM_FRAME
    push rbx
    push r12
    call dict_new
    mov r12, rax

    ; Exception hierarchy
    lea rdi, [rel xxch_n_ChannelError]
    lea rsi, [rel exc_RuntimeError_type]
    call xxch_exc_make
    mov [rel xxch_err_base], rax
    lea rdi, [rel xxch_n_ChannelNotFound]
    mov rsi, [rel xxch_err_base]
    call xxch_exc_make
    mov [rel xxch_err_notfound], rax
    lea rdi, [rel xxch_n_ChannelClosed]
    mov rsi, [rel xxch_err_base]
    call xxch_exc_make
    mov [rel xxch_err_closed], rax
    lea rdi, [rel xxch_n_ChannelEmpty]
    mov rsi, [rel xxch_err_base]
    call xxch_exc_make
    mov [rel xxch_err_empty], rax
    lea rdi, [rel xxch_n_ChannelNotEmpty]
    mov rsi, [rel xxch_err_base]
    call xxch_exc_make
    mov [rel xxch_err_notempty], rax

    ; ChannelID tp_dict: __int__, __index__, and getsets (end, send, recv)
    call dict_new
    mov rbx, rax
    lea rdi, [rel xxch_channelid_type]
    mov [rdi + PyTypeObject.tp_dict], rbx

    lea rdi, [rel cid_dunder_int]
    lea rsi, [rel xxch_n_dunder_int]
    call builtin_func_new
    mov [rbp - XXM_8], rax
    lea rdi, [rel xxch_n_dunder_int]
    call str_intern_cstr
    mov [rbp - XXM_16], rax
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rbp - XXM_8]
    call dict_set_str
    mov rdi, [rbp - XXM_16]
    call obj_decref
    mov rdi, [rbp - XXM_8]
    call obj_decref

    lea rdi, [rel cid_dunder_int]
    lea rsi, [rel xxch_n_dunder_index]
    call builtin_func_new
    mov [rbp - XXM_8], rax
    lea rdi, [rel xxch_n_dunder_index]
    call str_intern_cstr
    mov [rbp - XXM_16], rax
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rbp - XXM_8]
    call dict_set_str
    mov rdi, [rbp - XXM_16]
    call obj_decref
    mov rdi, [rbp - XXM_8]
    call obj_decref

    mov rdi, rbx
    lea rsi, [rel xxch_n_end]
    lea rdx, [rel cid_get_end]
    xor ecx, ecx
    call dict_add_getset        ; err: fresh dict
    mov rdi, rbx
    lea rsi, [rel xxch_n_send_end]
    lea rdx, [rel cid_get_send]
    xor ecx, ecx
    call dict_add_getset        ; err: fresh dict
    mov rdi, rbx
    lea rsi, [rel xxch_n_recv_end]
    lea rdx, [rel cid_get_recv]
    xor ecx, ecx
    call dict_add_getset        ; err: fresh dict
    lea rdi, [rel xxch_channelid_type]
    call type_stamp_methods

    ; Publish ChannelID and exception classes
%macro XXCH_PUB 2
    lea rdi, [rel %1]
    call str_intern_cstr
    mov [rbp - XXM_8], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, %2
    call dict_set_str
    mov rdi, [rbp - XXM_8]
    call obj_decref
%endmacro
    lea rbx, [rel xxch_channelid_type]
    XXCH_PUB xxch_n_ChannelID, rbx
    XXCH_PUB xxch_n_ChannelError, [rel xxch_err_base]
    XXCH_PUB xxch_n_ChannelNotFound, [rel xxch_err_notfound]
    XXCH_PUB xxch_n_ChannelClosed, [rel xxch_err_closed]
    XXCH_PUB xxch_n_ChannelEmpty, [rel xxch_err_empty]
    XXCH_PUB xxch_n_ChannelNotEmpty, [rel xxch_err_notempty]

    MODULE_ADD_FUNC xxch_create, xxch_n_create
    MODULE_ADD_FUNC_KW xxch_destroy, xxch_n_destroy
    MODULE_ADD_FUNC xxch_list_all, xxch_n_list_all
    MODULE_ADD_FUNC_KW xxch_list_interpreters, xxch_n_list_interps
    MODULE_ADD_FUNC_KW xxch_send, xxch_n_send
    MODULE_ADD_FUNC_KW xxch_recv, xxch_n_recv
    MODULE_ADD_FUNC_KW xxch_close, xxch_n_close
    MODULE_ADD_FUNC_KW xxch_release, xxch_n_release
    MODULE_ADD_FUNC_KW xxch_channel_id, xxch_n_channel_id

    CSTRING rdi, "_xxinterpchannels"
    call str_from_cstr_heap
    mov [rbp - XXM_8], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - XXM_8]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxinterpchannels_module_create

;; ============================================================================
;; xxch_reset_after_fork() -> void
;; Reset xxch_lock in a forked child.
;; ============================================================================
global xxch_reset_after_fork
DEF_FUNC_BARE xxch_reset_after_fork
    mov dword [rel xxch_lock], 0
    ret
END_FUNC xxch_reset_after_fork
