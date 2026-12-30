; xxinterpchannels.asm - the _xxinterpchannels module.
;
; Channels are process-global bridges between interpreters: a bounded-by-
; nothing FIFO of shareable Values guarded by one pthread mutex + condvar
; per channel.  A channel's send/recv ends associate with an interpreter
; lazily, on its first send/recv, and close() drops the current
; interpreter's association; an end is closed when no interpreter holds it.
; ChannelID is a small immutable type: an int id plus which ends it names.

%include "interpstate.inc"
%include "macros.inc"
%include "object.inc"
%include "compiler.inc"
%include "clinic.inc"

extern ap_malloc
extern ap_free
extern ap_memmove
extern ap_memset
extern pthread_mutex_init
extern pthread_cond_init
extern pthread_mutex_lock
extern pthread_mutex_unlock
extern pthread_cond_wait
extern pthread_cond_signal
extern interp_current
extern gc_alloc
extern gc_track
extern gc_untrack
extern gc_dealloc
extern obj_decref
extern obj_incref
extern obj_as_index
extern val_from_i64
extern set_exception
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_RuntimeError_type
extern str_from_cstr_heap
extern str_intern_cstr
extern str_concat
extern int_base_str
extern list_new
extern list_append
extern dict_new
extern dict_set_str
extern dict_add_getset
extern core_publish_str
extern tuple_new
extern instance_setattr
extern type_type
extern math_to_double
extern float_type
extern obj_is_true
extern type_stamp_methods
extern type_from_parts
extern builtin_func_new
extern module_new
extern clinic_bind
extern bool_true
extern bool_false
extern xx_is_shareable

; Channel struct offsets (heap, ap_malloc)
CH_ID        equ 0
CH_LOCK      equ 8            ; 48 bytes
CH_COND      equ 56           ; 64 bytes
CH_QUEUE     equ 120          ; PyListObject* of pending Values
CH_SEND_CLOSED equ 128        ; dword
CH_RECV_CLOSED equ 132        ; dword
CH_SEND_N    equ 136          ; qword count of send users
CH_RECV_N    equ 144          ; qword count of recv users
CH_SEND_USERS equ 152         ; 16 qwords of interp ids
CH_RECV_USERS equ 280         ; 16 qwords of interp ids
CH_SIZE      equ 408

; ChannelID instance: OB_HEAD (24) + id + end bits
CID_ID       equ 24
CID_END      equ 32
CID_SIZE     equ 40
CID_END_SEND equ 1
CID_END_RECV equ 2

section .bss
alignb 64
xxch_list:   resq 1
xxch_list_n: resq 1
xxch_list_cap: resq 1
xxch_next_id: resq 1
xxch_err_base: resq 1
xxch_err_notfound: resq 1
xxch_err_closed: resq 1
xxch_err_empty: resq 1
xxch_err_notempty: resq 1
xxch_err_full: resq 1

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
xxch_n_ChannelFull:     db "ChannelFullError", 0
xxch_n_end:             db "end", 0
xxch_n_send_end:        db "send", 0
xxch_n_recv_end:        db "recv", 0
xxch_n_module:          db "_xxinterpchannels", 0
xxch_n_dunder_module:   db "__module__", 0
xxch_n_dunder_int:      db "__int__", 0
xxch_n_dunder_index:    db "__index__", 0
xxch_e_notfound:        db "channel not found", 0
xxch_e_closed:          db "channel closed", 0
xxch_e_notempty:        db "channel not empty", 0
xxch_e_shareable:       db "object is not shareable", 0
xxch_e_badend:          db "at least one of send/recv must be true", 0
xxch_e_nargs:           db "_xxinterpchannels: wrong number of arguments", 0
xxch_s_send:            db "send", 0
xxch_s_recv:            db "recv", 0
xxch_s_both:            db "both", 0
xxch_tp_name:           db "_xxinterpchannels.ChannelID", 0

section .text

;; xxch_raise(rdi = exc type, rsi = cstr) -> rax = 0
DEF_FUNC_LOCAL xxch_raise
    call set_exception
    xor eax, eax
    leave
    ret
END_FUNC xxch_raise

;; xxch_find(rdi = id) -> rax = Channel* or 0
DEF_FUNC_LOCAL xxch_find
    push rbx
    xor eax, eax
    cmp qword [rel xxch_list_n], 0
    je .done
    mov rbx, [rel xxch_list]
    xor ecx, ecx
.loop:
    cmp rcx, [rel xxch_list_n]
    jae .done
    mov rax, [rbx + rcx*8]
    cmp [rax + CH_ID], rdi
    je .done
    inc rcx
    jmp .loop
.done:
    pop rbx
    leave
    ret
END_FUNC xxch_find

;; ============================================================================
;; xxch_cid_make(rdi = id, rsi = end bits) -> rax = ChannelID Value or 0
;; ============================================================================
XCM_16 equ 16
XCM_8 equ 8
DEF_FUNC xxch_cid_make, 24
    push rbx
    mov [rbp - XCM_8], rdi
    mov [rbp - XCM_16], rsi
    mov edi, CID_SIZE
    lea rsi, [rel xxch_channelid_type]
    call gc_alloc
    test rax, rax
    jz .fail
    mov rbx, rax
    mov rax, [rbp - XCM_8]
    mov [rbx + CID_ID], rax
    mov rax, [rbp - XCM_16]
    mov [rbx + CID_END], rax
    mov rdi, rbx
    call gc_track
    mov rax, rbx
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC xxch_cid_make

;; xxch_cid_id(rdi = Value) -> rax = id, or -1 with exception pending
DEF_FUNC_LOCAL xxch_cid_id
    V_TEST_PTR rdi, rax
    ja .int
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, xxch_channelid_type
    je .cid
    ; not a ChannelID: fall through to int coercion
.int:
    call obj_as_index ; err: checked by caller via rax < 0
    leave
    ret
.cid:
    mov rax, [rdi + CID_ID]
    leave
    ret
END_FUNC xxch_cid_id

;; xxch_lock(rdi = Channel*) -> nothing
DEF_FUNC_LOCAL xxch_lock
    lea rdi, [rdi + CH_LOCK]
    call pthread_mutex_lock wrt ..plt
    leave
    ret
END_FUNC xxch_lock

;; xxch_unlock(rdi = Channel*) -> nothing
DEF_FUNC_LOCAL xxch_unlock
    lea rdi, [rdi + CH_LOCK]
    call pthread_mutex_unlock wrt ..plt
    leave
    ret
END_FUNC xxch_unlock

;; xxch_signal(rdi = Channel*) -> nothing
DEF_FUNC_LOCAL xxch_signal
    lea rdi, [rdi + CH_COND]
    call pthread_cond_signal wrt ..plt
    leave
    ret
END_FUNC xxch_signal

;; xxch_assoc(rdi = Channel*, rsi = interp id, rdx = end bit) -> nothing
XCA_16 equ 16
XCA_8 equ 8
DEF_FUNC_LOCAL xxch_assoc, 16
    push rbx
    push r12
    push r13
    mov [rbp - XCA_8], rdi
    mov [rbp - XCA_16], rsi
    mov rbx, rdi
    test edx, edx
    jz .recv
    lea r12, [rbx + CH_SEND_USERS]
    lea r13, [rbx + CH_SEND_N]
    jmp .scan
.recv:
    lea r12, [rbx + CH_RECV_USERS]
    lea r13, [rbx + CH_RECV_N]
.scan:
    mov rcx, [r13]
    xor edx, edx
.loop:
    cmp rdx, rcx
    jae .add
    cmp [r12 + rdx*8], rsi
    je .done
    inc rdx
    jmp .loop
.add:
    cmp rcx, 16
    jae .done
    mov [r12 + rcx*8], rsi
    inc qword [r13]
    pop r13
    pop r12
    pop rbx
    leave
    ret
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_assoc

;; xxch_disassoc(rdi = Channel*, rsi = interp id, rdx = end bit)
;;   -> rax = 1 if no users remain on that end, else 0
XCD_8 equ 8
DEF_FUNC_LOCAL xxch_disassoc, 24
    push rbx
    push r12
    push r13
    mov [rbp - XCD_8], rdi
    mov rbx, rdi
    test edx, edx
    jz .recv
    lea r12, [rbx + CH_SEND_USERS]
    lea r13, [rbx + CH_SEND_N]
    jmp .scan
.recv:
    lea r12, [rbx + CH_RECV_USERS]
    lea r13, [rbx + CH_RECV_N]
.scan:
    mov rcx, [r13]
    xor edx, edx
.loop:
    cmp rdx, rcx
    jae .none
    cmp [r12 + rdx*8], rsi
    je .found
    inc rdx
    jmp .loop
.found:
    ; shift left
    mov rax, rcx
    dec rax
    shl rax, 3
    lea rdi, [r12 + rdx*8]
    lea rsi, [rdi + 8]
    call ap_memmove
    dec qword [r13]
    jmp .counted
.none:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
.counted:
    mov rax, [r13]
    test rax, rax
    setz al
    movzx eax, al
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_disassoc

;; _xxinterpchannels.create() -> ChannelID
DEF_FUNC_LOCAL xxch_create, 24
    push rbx
    mov edi, CH_SIZE
    call ap_malloc
    test rax, rax
    jz .fail
    mov rbx, rax
    mov rdi, rax
    xor esi, esi
    mov edx, CH_SIZE
    call ap_memset
    lea rdi, [rbx + CH_LOCK]
    xor esi, esi
    call pthread_mutex_init wrt ..plt
    lea rdi, [rbx + CH_COND]
    xor esi, esi
    call pthread_cond_init wrt ..plt
    xor edi, edi
    call list_new
    mov [rbx + CH_QUEUE], rax
    ; next id
    inc qword [rel xxch_next_id]
    mov rax, [rel xxch_next_id]
    mov [rbx + CH_ID], rax
    ; register
    mov rax, [rel xxch_list_n]
    cmp rax, [rel xxch_list_cap]
    jb .room
    mov edi, 8
    call ap_malloc
    mov [rel xxch_list], rax
    mov qword [rel xxch_list_cap], 8
.room:
    mov rax, [rel xxch_list_n]
    mov rcx, [rel xxch_list]
    mov [rcx + rax*8], rbx
    inc qword [rel xxch_list_n]
    mov rdi, [rbx + CH_ID]
    mov esi, CID_END_SEND | CID_END_RECV
    call xxch_cid_make
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC xxch_create

;; _xxinterpchannels.destroy(cid) -> None
DEF_FUNC_LOCAL xxch_destroy, 8
    push rbx
    cmp rsi, 1
    jne .nargs
    mov rdi, [rdi]
    call xxch_cid_id
    test rax, rax
    js .fail
    mov rdi, rax
    call xxch_find
    test rax, rax
    jz .notfound
    mov rbx, rax
    ; remove from registry
    xor ecx, ecx
.loop:
    cmp rcx, [rel xxch_list_n]
    jae .removed
    mov rax, [rel xxch_list]
    cmp [rax + rcx*8], rbx
    je .found
    inc rcx
    jmp .loop
.found:
    mov rax, [rel xxch_list_n]
    dec rax
    sub rax, rcx
    shl rax, 3
    mov rdx, rax
    lea rdi, [rel xxch_list]
    mov rdi, [rdi]
    lea rsi, [rdi + rcx*8 + 8]
    call ap_memmove
    dec qword [rel xxch_list_n]
.removed:
    mov rdi, [rbx + CH_QUEUE]
    call obj_decref
    mov rdi, rbx
    call ap_free
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.nargs:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel xxch_e_nargs]
    call set_exception
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
.notfound:
    mov rdi, [rel xxch_err_notfound]
    lea rsi, [rel xxch_e_notfound]
    call set_exception
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC xxch_destroy

;; _xxinterpchannels.list_all() -> list of ChannelID
XXLA_I equ 8
DEF_FUNC_LOCAL xxch_list_all, 24
    push rbx
    xor edi, edi
    call list_new
    test rax, rax
    jz .fail
    mov rbx, rax
    xor ecx, ecx
.loop:
    cmp rcx, [rel xxch_list_n]
    jae .done
    mov rax, [rel xxch_list]
    mov rax, [rax + rcx*8]
    mov rdi, [rax + CH_ID]
    mov esi, CID_END_SEND | CID_END_RECV
    call xxch_cid_make
    mov [rbp - XXLA_I], rcx
    mov rdi, rbx
    mov rsi, rax
    call list_append ; err: Fails only on OOM; ignored
    mov rcx, [rbp - XXLA_I]
    inc rcx
    jmp .loop
.done:
    mov rax, rbx
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC xxch_list_all

;; _xxinterpchannels.list_interpreters(cid, *, send=True) -> list of int ids
XXLI_OUT equ 8
XXLI_FRAME equ 16
XXLI_24 equ 24
XXLI_I equ 32
XXLI_16 equ 16
DEF_FUNC_LOCAL xxch_list_interpreters, 32
    push rbx
    push r12
    lea rdx, [rel xxli_spec]
    lea rcx, [rbp - XXLI_24]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - XXLI_24]
    call xxch_cid_id
    test rax, rax
    js .fail
    mov rdi, rax
    call xxch_find
    test rax, rax
    jz .notfound
    mov rbx, rax
    ; send kwarg: default True
    mov rdi, [rbp - XXLI_16]
    test rdi, rdi
    jz .send_default
    call obj_is_true ; err: -1 would be caught by the caller check
    test eax, eax
    jz .recv
.send_default:
    lea rsi, [rbx + CH_SEND_USERS]
    mov rcx, [rbx + CH_SEND_N]
    jmp .build
.recv:
    lea rsi, [rbx + CH_RECV_USERS]
    mov rcx, [rbx + CH_RECV_N]
.build:
    push rsi
    push rcx
    xor edi, edi
    call list_new
    test rax, rax
    jz .fail
    mov r12, rax
    xor edx, edx
.bl:
    cmp rdx, [rsp]
    jae .bdone
    mov rax, [rsp + 8]
    mov rdi, [rax + rdx*8]
    call val_from_i64
    mov [rbp - XXLI_I], rdx
    mov rdi, r12
    mov rsi, rax
    call list_append ; err: Fails only on OOM; ignored
    mov rdx, [rbp - XXLI_I]
    inc rdx
    jmp .bl
.bdone:
    pop rcx
    pop rsi
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.notfound:
    mov rdi, [rel xxch_err_notfound]
    lea rsi, [rel xxch_e_notfound]
    call set_exception
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_list_interpreters

;; _xxinterpchannels.send(cid, obj) -> None
XXS_OUT equ 8
XXS_FRAME equ 32
XXS_24 equ 24
XXS_ID equ 8
XXS_16 equ 16
DEF_FUNC_LOCAL xxch_send, 32
    push rbx
    push r12
    lea rdx, [rel xxs_spec]
    lea rcx, [rbp - XXS_24]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - XXS_24]
    call xxch_cid_id
    test rax, rax
    js .fail
    mov rdi, rax
    call xxch_find
    test rax, rax
    jz .notfound
    mov rbx, rax
    mov rdi, [rbp - XXS_16]
    call xx_is_shareable
    lea rcx, [rel bool_true]
    cmp rax, rcx
    jne .shareable
    ; lock, associate, check closed, append, signal
    mov rdi, rbx
    call xxch_lock
    call interp_current
    mov rdi, [rax + InterpState.id]
    mov [rbp - XXS_ID], rdi
    mov rdi, rbx
    mov rsi, [rbp - XXS_ID]
    mov edx, CID_END_SEND
    call xxch_assoc
    cmp dword [rbx + CH_SEND_CLOSED], 0
    jne .closed
    mov rdi, [rbx + CH_QUEUE]
    mov rsi, [rbp - XXS_16]
    call list_append ; err: Fails only on OOM; ignored
    mov rdi, rbx
    call xxch_signal
    mov rdi, rbx
    call xxch_unlock
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.closed:
    mov rdi, rbx
    call xxch_unlock
    mov rdi, [rel xxch_err_closed]
    lea rsi, [rel xxch_e_closed]
    call set_exception
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.notfound:
    mov rdi, [rel xxch_err_notfound]
    lea rsi, [rel xxch_e_notfound]
    call set_exception
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.shareable:
    mov rdi, [rel exc_TypeError_type]
    lea rsi, [rel xxch_e_shareable]
    call set_exception
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_send

;; _xxinterpchannels.recv(cid, default=missing) -> obj
XXR_OUT equ 8
XXR_FRAME equ 32
XXR_24 equ 24
XXR_ID equ 8
XXR_16 equ 16
DEF_FUNC_LOCAL xxch_recv, 32
    push rbx
    push r12
    lea rdx, [rel xxr_spec]
    lea rcx, [rbp - XXR_24]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - XXR_24]
    call xxch_cid_id
    test rax, rax
    js .fail
    mov rdi, rax
    call xxch_find
    test rax, rax
    jz .notfound
    mov rbx, rax
    mov rdi, rbx
    call xxch_lock
    call interp_current
    mov rdi, [rax + InterpState.id]
    mov [rbp - XXR_ID], rdi
    mov rdi, rbx
    mov rsi, [rbp - XXR_ID]
    mov edx, CID_END_RECV
    call xxch_assoc
.wait:
    mov rdi, [rbx + CH_QUEUE]
    cmp qword [rdi + PyListObject.ob_size], 0
    jne .pop
    cmp dword [rbx + CH_RECV_CLOSED], 0
    jne .closed
    ; default given? non-blocking
    mov rdi, [rbp - XXR_16]
    test rdi, rdi
    jnz .default
    lea rdi, [rbx + CH_COND]
    lea rsi, [rbx + CH_LOCK]
    call pthread_cond_wait wrt ..plt
    jmp .wait
.pop:
    mov rdi, [rbx + CH_QUEUE]
    mov rcx, [rdi + PyListObject.ob_item]
    mov r12, [rcx]
    ; shift left
    mov rax, [rdi + PyListObject.ob_size]
    dec rax
    shl rax, 3
    mov rdx, rax
    mov rdi, rcx
    lea rsi, [rcx + 8]
    call ap_memmove
    mov rdi, [rbx + CH_QUEUE]
    dec qword [rdi + PyListObject.ob_size]
    mov rdi, rbx
    call xxch_unlock
    call obj_incref
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.closed:
    mov rdi, rbx
    call xxch_unlock
    mov rdi, [rel xxch_err_closed]
    lea rsi, [rel xxch_e_closed]
    call set_exception
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.default:
    mov rdi, rbx
    call xxch_unlock
    mov rax, [rbp - XXR_16]
    call obj_incref
    pop r12
    pop rbx
    leave
    ret
.notfound:
    mov rdi, [rel xxch_err_notfound]
    lea rsi, [rel xxch_e_notfound]
    call set_exception
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_recv

;; _xxinterpchannels.close(cid, *, send=True, recv=True, force=False) -> None
XXC_OUT equ 8
XXC_FRAME equ 32
XXC_40 equ 40
XXC_32 equ 32
XXC_24 equ 24
XXC_16 equ 16
DEF_FUNC_LOCAL xxch_close, 48
    push rbx
    push r12
    lea rdx, [rel xxc_spec]
    lea rcx, [rbp - XXC_40]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - XXC_40]
    call xxch_cid_id
    test rax, rax
    js .fail
    mov rdi, rax
    call xxch_find
    test rax, rax
    jz .notfound
    mov rbx, rax
    mov rdi, rbx
    call xxch_lock
    call interp_current
    mov r12, [rax + InterpState.id]
    ; send kwarg (default True)
    mov rdi, [rbp - XXC_32]
    test rdi, rdi
    jz .do_send
    call obj_is_true ; err: -1 would be caught by the caller check
    test eax, eax
    jz .skip_send
.do_send:
    mov rdi, rbx
    mov rsi, r12
    mov edx, CID_END_SEND
    call xxch_disassoc
    test eax, eax
    jz .skip_send
    mov dword [rbx + CH_SEND_CLOSED], 1
.skip_send:
    ; recv kwarg (default True)
    mov rdi, [rbp - XXC_24]
    test rdi, rdi
    jz .do_recv
    call obj_is_true ; err: -1 would be caught by the caller check
    test eax, eax
    jz .done
.do_recv:
    ; force kwarg
    mov rdi, [rbp - XXC_16]
    test rdi, rdi
    jz .unforced
    call obj_is_true ; err: -1 would be caught by the caller check
    test eax, eax
    jnz .forced
.unforced:
    mov rdi, [rbx + CH_QUEUE]
    cmp qword [rdi + PyListObject.ob_size], 0
    jne .notempty
    jmp .do_disassoc
.forced:
    ; drain queue
    mov rdi, [rbx + CH_QUEUE]
.drain:
    cmp qword [rdi + PyListObject.ob_size], 0
    je .do_disassoc
    mov rcx, [rdi + PyListObject.ob_item]
    mov rsi, [rcx]
    mov rax, [rdi + PyListObject.ob_size]
    dec rax
    shl rax, 3
    sub rsp, 8
    push rdi
    push rcx
    push rsi
    lea rdi, [rcx + 8]
    lea rsi, [rcx + 16]
    call ap_memmove
    pop rsi
    pop rcx
    pop rdi
    add rsp, 8
    dec qword [rdi + PyListObject.ob_size]
    call obj_decref
    jmp .drain
.do_disassoc:
    mov rdi, rbx
    mov rsi, r12
    mov edx, CID_END_RECV
    call xxch_disassoc
    test eax, eax
    jz .done
    mov dword [rbx + CH_RECV_CLOSED], 1
.done:
    mov rdi, rbx
    call xxch_signal
    mov rdi, rbx
    call xxch_unlock
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.notempty:
    mov rdi, rbx
    call xxch_unlock
    mov rdi, [rel xxch_err_notempty]
    lea rsi, [rel xxch_e_notempty]
    call set_exception
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.notfound:
    mov rdi, [rel xxch_err_notfound]
    lea rsi, [rel xxch_e_notfound]
    call set_exception
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_close

;; _xxinterpchannels.release(cid, *, send=None, recv=None, force=True) -> None
XXL_OUT equ 8
XXL_FRAME equ 32
XXL_40 equ 40
DEF_FUNC_LOCAL xxch_release, 64
    push rbx
    push r12
    lea rdx, [rel xxrel_spec]
    lea rcx, [rbp - XXL_40]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - XXL_40]
    call xxch_cid_id
    test rax, rax
    js .fail
    mov rdi, rax
    call xxch_find
    test rax, rax
    jz .notfound
    mov rbx, rax
    ; default send=recv=True, force=True: close both, forced
    call xxch_lock
    call interp_current
    mov r12, [rax + InterpState.id]
    ; drain queue
    mov rdi, [rbx + CH_QUEUE]
.drain:
    cmp qword [rdi + PyListObject.ob_size], 0
    je .dis
    mov rcx, [rdi + PyListObject.ob_item]
    mov rsi, [rcx]
    sub rsp, 8
    push rsi
    push rdi
    push rcx
    mov rax, [rdi + PyListObject.ob_size]
    dec rax
    shl rax, 3
    lea rdi, [rcx + 8]
    lea rsi, [rcx + 16]
    call ap_memmove
    pop rcx
    pop rdi
    pop rsi
    add rsp, 8
    dec qword [rdi + PyListObject.ob_size]
    call obj_decref
    jmp .drain
.dis:
    mov rdi, rbx
    mov rsi, r12
    mov edx, CID_END_SEND
    call xxch_disassoc
    test eax, eax
    jz .dis2
    mov dword [rbx + CH_SEND_CLOSED], 1
.dis2:
    mov rdi, rbx
    mov rsi, r12
    mov edx, CID_END_RECV
    call xxch_disassoc
    test eax, eax
    jz .done
    mov dword [rbx + CH_RECV_CLOSED], 1
.done:
    mov rdi, rbx
    call xxch_signal
    mov rdi, rbx
    call xxch_unlock
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.notfound:
    mov rdi, [rel xxch_err_notfound]
    lea rsi, [rel xxch_e_notfound]
    call set_exception
.fail:
    xor eax, eax
    pop r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_release

;; _xxinterpchannels._channel_id(id, *, send=None, recv=None, force=False,
;;                               _resolve=True) -> ChannelID
XXID_OUT equ 8
XXID_FRAME equ 32
XXID_48 equ 48
XXID_40 equ 40
XXID_32 equ 32
XXID_24 equ 24
XXID_16 equ 16
DEF_FUNC_LOCAL xxch_channel_id, 64
    push rbx
    push r12
    lea rdx, [rel xxid_spec]
    lea rcx, [rbp - XXID_48]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - XXID_48]
    call obj_as_index ; err: checked by js below
    test rax, rax
    js .fail
    mov r12, rax
    ; force kwarg (OUT+24)
    mov rdi, [rbp - XXID_40]
    test rdi, rdi
    jz .check_exist
    call obj_is_true ; err: -1 would be caught by the caller check
    test eax, eax
    jnz .have_id
.check_exist:
    mov rdi, r12
    call xxch_find
    test rax, rax
    jz .notfound
.have_id:
    ; send/recv: both None -> both; else given ones only
    mov rdi, [rbp - XXID_32]
    test rdi, rdi
    jnz .send_given
    mov rdi, [rbp - XXID_24]
    test rdi, rdi
    jnz .recv_only
    mov rdi, r12
    mov esi, CID_END_SEND | CID_END_RECV
    call xxch_cid_make
    pop r12
    pop rbx
    leave
    ret
.send_given:
    call obj_is_true ; err: -1 would be caught by the caller check
    mov rbx, rax                    ; 0/1
    mov rdi, [rbp - XXID_16]
    test rdi, rdi
    jz .send_only
    call obj_is_true ; err: -1 would be caught by the caller check
    test eax, eax
    jz .send_only
    ; both
    mov rdi, r12
    mov esi, CID_END_SEND | CID_END_RECV
    call xxch_cid_make
    pop r12
    pop rbx
    leave
    ret
.send_only:
    test ebx, ebx
    jz .badend
    mov rdi, r12
    mov esi, CID_END_SEND
    call xxch_cid_make
    pop r12
    pop rbx
    leave
    ret
.recv_only:
    call obj_is_true ; err: -1 would be caught by the caller check
    test eax, eax
    jz .badend
    mov rdi, r12
    mov esi, CID_END_RECV
    call xxch_cid_make
    pop r12
    pop rbx
    leave
    ret
.badend:
    mov rdi, [rel exc_ValueError_type]
    lea rsi, [rel xxch_e_badend]
    call set_exception
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.notfound:
    mov rdi, [rel xxch_err_notfound]
    lea rsi, [rel xxch_e_notfound]
    call set_exception
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_channel_id

;; ---------------------------------------------------------------------------
;; ChannelID type
;; ---------------------------------------------------------------------------

;; cid_dealloc(rdi = ChannelID) -> nothing
DEF_FUNC_LOCAL cid_dealloc, 8
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC cid_dealloc

;; cid_dunder_int(rdi = args, rsi = nargs) -> rax = int Value of id
DEF_FUNC_BARE_LOCAL cid_dunder_int ; lint: not-a-method
    test rsi, rsi
    jz .bound
    mov rdi, [rdi]                ; unbound: args[0] = self
    jmp .have
.bound:
    mov rdi, [rdx + PyBuiltinObject.func_self]
.have:
    jmp cid_int                ; func_ptr is tail-called
END_FUNC cid_dunder_int

;; cid_int(rdi = ChannelID) -> rax = int Value of id
DEF_FUNC_BARE_LOCAL cid_int
    sub rsp, 8
    mov rdi, [rdi + CID_ID]
    call val_from_i64
    add rsp, 8
    ret
END_FUNC cid_int

;; cid_digits(rdi = ChannelID, rsi = frame slot for digit C string)
;;   -> rax = digit C string
DEF_FUNC_LOCAL cid_digits, 8
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + CID_ID]
    call val_from_i64
    mov rdi, rax
    mov esi, 10
    xor edx, edx
    call int_base_str
    pop rbx
    leave
    ret
END_FUNC cid_digits

;; cid_str(rdi = ChannelID) -> rax = decimal string
DEF_FUNC_LOCAL cid_str, 8
    push rbx
    mov rbx, rdi
    call cid_digits
    mov rdi, rax
    call str_from_cstr_heap
    pop rbx
    leave
    ret
END_FUNC cid_str

;; cid_repr(rdi = ChannelID) -> rax = "ChannelID(...)"
CIDR_8 equ 8
CIDR_FIRST equ 16
DEF_FUNC_LOCAL cid_repr, 16
    push rbx
    push r12
    mov [rbp - CIDR_8], rdi
    call cid_digits
    mov r12, rax
    CSTRING rdi, "ChannelID("
    call str_from_cstr_heap
    mov [rbp - CIDR_FIRST], rax
    mov rdi, r12
    call str_from_cstr_heap
    mov rdi, [rbp - CIDR_FIRST]
    mov rsi, rax
    call str_concat ; err: Fails only on OOM; ignored
    mov r12, rax                    ; "ChannelID(<id>" so far
    mov rdi, [rbp - CIDR_FIRST]
    call obj_decref
    ; end suffix
    mov rdi, [rbp - CIDR_8]
    mov rcx, [rdi + CID_END]
    cmp rcx, CID_END_SEND | CID_END_RECV
    je .both
    cmp rcx, CID_END_SEND
    je .send
    CSTRING rdi, ", recv=True)"
    jmp .suffix
.send:
    CSTRING rdi, ", send=True)"
    jmp .suffix
.both:
    CSTRING rdi, ")"
.suffix:
    call str_from_cstr_heap
    mov rdi, r12
    mov rsi, rax
    call str_concat ; err: Fails only on OOM; ignored
    mov [rbp - CIDR_FIRST], rax
    mov rdi, r12
    call obj_decref
    mov rax, [rbp - CIDR_FIRST]
    pop r12
    pop rbx
    leave
    ret
END_FUNC cid_repr

;; cid_hash(rdi = ChannelID) -> rax = hash (id as int hash)
DEF_FUNC_LOCAL cid_hash
    mov rdi, [rdi + CID_ID]
    call val_from_i64
    mov rdi, rax
    extern obj_hash
    call obj_hash ; err: Fails only on OOM; ignored
    leave
    ret
END_FUNC cid_hash

;; cid_richcompare(rdi = ChannelID, rsi = other, rdx = op) -> rax
CIDRC_16 equ 16
CIDRC_8 equ 8
DEF_FUNC_LOCAL cid_richcompare, 24
    push rbx
    push r12
    push r13
    mov [rbp - CIDRC_8], rdi
    mov [rbp - CIDRC_16], rsi
    mov rbx, [rdi + CID_ID]
    ; other: ChannelID / int / float
    mov rdi, rsi
    V_TEST_PTR rdi, rax
    ja .int
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, xxch_channelid_type
    je .cid
    IS_TYPE rax, float_type
    je .float
.int:
    ; int compare: obj_as_index
    call obj_as_index ; err: not an int -> NotImplemented
    test rax, rax
    js .notimpl
    cmp rax, rbx
    jmp .cmp_done
.cid:
    mov rax, [rdi + CID_ID]
    cmp rax, rbx
    jmp .cmp_done
.float:
    ; compare as double
    mov rdi, rsi
        call math_to_double ; err: checked by test eax below
    test eax, eax
    jz .notimpl
    movsd xmm1, [rel xxch_f64_one]
    cvtsi2sd xmm0, rbx
    ucomisd xmm0, xmm1
    jp .notimpl
    ; fallthrough: numeric compare via xmm0 vs xmm1
.float_cmp:
    ; xmm0 = id as double, xmm1 = other; save compare in r12d (-1/0/1)
    ucomisd xmm0, xmm1
    jp .notimpl
    setb r12b
    seta r13b
    movzx r12d, r12b
    movzx r13d, r13b
    sub r12d, r13d
    ; op in rdx: PY_LT/LE/EQ/NE/GT/GE
    cmp edx, PY_EQ
    je .f_eq
    cmp edx, PY_NE
    je .f_ne
    cmp edx, PY_LT
    je .f_lt
    cmp edx, PY_LE
    je .f_le
    cmp edx, PY_GT
    je .f_gt
    cmp edx, PY_GE
    je .f_ge
    jmp .notimpl
.f_eq:
    test r12d, r12d
    jz .yes
    jmp .no
.f_ne:
    test r12d, r12d
    jnz .yes
    jmp .no
.f_lt:
    test r12d, r12d
    jl .yes
    jmp .no
.f_le:
    test r12d, r12d
    jle .yes
    jmp .no
.f_gt:
    test r12d, r12d
    jg .yes
    jmp .no
.f_ge:
    test r12d, r12d
    jge .yes
    jmp .no
.cmp_done:
    ; save rax-rbx compare in r12d (-1/0/1) before dispatching on rdx
    cmp rax, rbx
    setl r12b
    setg r13b
    movzx r12d, r12b
    movzx r13d, r13b
    sub r12d, r13d
    ; op in rdx: PY_LT/LE/EQ/NE/GT/GE
    cmp edx, PY_EQ
    je .eq
    cmp edx, PY_NE
    je .ne
    cmp edx, PY_LT
    je .lt
    cmp edx, PY_LE
    je .le
    cmp edx, PY_GT
    je .gt
    cmp edx, PY_GE
    je .ge
    jmp .notimpl
.eq:
    test r12d, r12d
    jz .yes
    jmp .no
.ne:
    test r12d, r12d
    jnz .yes
    jmp .no
.lt:
    test r12d, r12d
    jl .yes
    jmp .no
.le:
    test r12d, r12d
    jle .yes
    jmp .no
.gt:
    test r12d, r12d
    jg .yes
    jmp .no
.ge:
    test r12d, r12d
    jge .yes
    jmp .no
.yes:
    lea rax, [rel bool_true]
    INCREF rax
    pop r13
    pop r12
    pop rbx
    leave
    ret
.no:
    lea rax, [rel bool_false]
    INCREF rax
    pop r13
    pop r12
    pop rbx
    leave
    ret
.notimpl:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cid_richcompare

;; cid_get_end(rdi = descr, rsi = obj, rdx = owner) -> rax = 'send'|'recv'|'both'
DEF_FUNC_LOCAL cid_get_end
    mov rcx, [rdi + CID_END]
    cmp rcx, CID_END_SEND
    je .send
    cmp rcx, CID_END_RECV
    je .recv
    lea rdi, [rel xxch_s_both]
    call str_intern_cstr
    leave
    ret
.send:
    lea rdi, [rel xxch_s_send]
    call str_intern_cstr
    leave
    ret
.recv:
    lea rdi, [rel xxch_s_recv]
    call str_intern_cstr
    leave
    ret
END_FUNC cid_get_end

;; cid_get_send(rdi = descr, rsi = obj, rdx = owner) -> rax = ChannelID send end
DEF_FUNC_LOCAL cid_get_send
    mov rdi, [rdi + CID_ID]
    mov esi, CID_END_SEND
    call xxch_cid_make
    leave
    ret
END_FUNC cid_get_send

;; cid_get_recv(rdi = descr, rsi = obj, rdx = owner) -> rax = ChannelID recv end
DEF_FUNC_LOCAL cid_get_recv
    mov rdi, [rdi + CID_ID]
    mov esi, CID_END_RECV
    call xxch_cid_make
    leave
    ret
END_FUNC cid_get_recv

section .data
align 8
xxch_f64_one: dq 0x3FF0000000000000

align 8
xxch_number_methods:
    times 16 dq 0
    dq cid_int                    ; nb_int
    dq 0                          ; nb_float
    times 2 dq 0
    dq cid_int                    ; nb_index
    times 12 dq 0

align 8
global xxch_channelid_type
xxch_channelid_type:
    dq 0x00000000FFFFFFFF                  ; ob_ref_local=IMMORTAL
    dq 0                                   ; ob_tid=0
    dq type_type                           ; ob_type
    dq xxch_tp_name                        ; tp_name
    dq CID_SIZE                            ; tp_basicsize
    dq cid_dealloc                         ; tp_dealloc
    dq cid_repr                            ; tp_repr
    dq cid_str                             ; tp_str
    dq cid_hash                            ; tp_hash
    dq 0                                   ; tp_call
    dq 0                                   ; tp_getattr
    dq instance_setattr                    ; tp_setattr
    dq cid_richcompare                     ; tp_richcompare
    dq 0                                   ; tp_iter
    dq 0                                   ; tp_iternext
    dq 0                                   ; tp_init
    dq 0                                   ; tp_new
    dq xxch_number_methods                 ; tp_as_number
    dq 0                                   ; tp_as_sequence
    dq 0                                   ; tp_as_mapping
    dq 0                                   ; tp_base
    dq 0                                   ; tp_dict
    dq 0                                   ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC ; tp_flags
    dq 0                                   ; tp_bases
    dq 0                                   ; tp_traverse
    dq 0                                   ; tp_clear
    dq 0                                   ; tp_dictoffset
    dq 0                                   ; tp_tailslots
    dq 0                                   ; tp_as_buffer
    dq 0                                   ; tp_version + tp_ver_pad
    dq 0                                   ; tp_descr_get
    dq 0                                   ; tp_descr_set

section .rodata
CLINIC_SPEC xxli_spec, "list_interpreters", 0, 1, 1, 1, "cid", "send"
CLINIC_SPEC xxs_spec, "send", 0, 2, 2, 2, "cid", "obj"
CLINIC_SPEC xxr_spec, "recv", 0, 1, 2, 1, "cid", "default"
CLINIC_SPEC xxc_spec, "close", 0, 1, 1, 1, "cid", "send", "recv", "force"
CLINIC_SPEC xxrel_spec, "release", 0, 1, 1, 1, "cid", "send", "recv", "force"
CLINIC_SPEC xxid_spec, "_channel_id", 0, 1, 1, 1, "id", "send", "recv", "force", "_resolve"
align 8

section .text
;; xxch_exc_make(rdi = name_cstr, rsi = base_type) -> rax = new exception type
XXE_FRAME equ 32
XXE_24 equ 24
XXE_16 equ 16
XXE_8 equ 8
DEF_FUNC_LOCAL xxch_exc_make, XXE_FRAME
    push rbx
    push r12
    mov [rbp - XXE_8], rdi
    mov [rbp - XXE_16], rsi
    mov edi, 1
    call tuple_new
    mov rbx, rax
    mov rax, [rbx + PyTupleObject.ob_item]
    mov rdi, [rbp - XXE_16]
    call obj_incref
    mov [rax], rdi
    call dict_new
    mov r12, rax
    lea rdi, [rel xxch_n_dunder_module]
    lea rsi, [rel xxch_n_module]
    mov rdx, r12
    call core_publish_str
    mov rdi, [rbp - XXE_8]
    call str_from_cstr_heap
    mov [rbp - XXE_24], rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call type_from_parts
    mov rdi, [rbp - XXE_24]
    call obj_decref
    mov rdi, rbx
    call obj_decref
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxch_exc_make

;; ============================================================================
;; xxinterpchannels_module_create() -> rax = owned module
;; ============================================================================
XXM_FRAME equ 24
XXM_8 equ 8
XXM_16 equ 16
DEF_FUNC xxinterpchannels_module_create, 32
    push rbx
    push r12
    call dict_new
    mov r12, rax
    ; exceptions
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
    lea rdi, [rel xxch_n_ChannelFull]
    mov rsi, [rel xxch_err_base]
    call xxch_exc_make
    mov [rel xxch_err_full], rax
    ; ChannelID type dict: getsets
    xor edi, edi
    call dict_new
    mov rbx, rax
    lea rdi, [rel xxch_channelid_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    ; __int__ / __index__ dunders (int() and __index__ look them up by name)
    lea rdi, [rel cid_dunder_int]
    lea rsi, [rel xxch_n_dunder_int]
    call builtin_func_new
    mov [rbp - XXM_8], rax
    lea rdi, [rel xxch_n_dunder_int]
    call str_intern_cstr
    mov [rbp - XXM_16], rax
    mov rdi, rbx
    mov rsi, [rbp - XXM_16]
    mov rdx, [rbp - XXM_8]
    call dict_set_str ; err: a fresh dict, cannot fail
    mov rdi, [rbp - XXM_16]
    call obj_decref
    lea rdi, [rel cid_dunder_int]
    lea rsi, [rel xxch_n_dunder_index]
    call builtin_func_new
    mov [rbp - XXM_8], rax
    lea rdi, [rel xxch_n_dunder_index]
    call str_intern_cstr
    mov [rbp - XXM_16], rax
    mov rdi, rbx
    mov rsi, [rbp - XXM_16]
    mov rdx, [rbp - XXM_8]
    call dict_set_str ; err: a fresh dict, cannot fail
    mov rdi, [rbp - XXM_16]
    call obj_decref
    mov rdi, rbx
    lea rsi, [rel xxch_n_end]
    lea rdx, [rel cid_get_end]
    xor ecx, ecx
    call dict_add_getset ; err: a fresh dict, cannot fail
    mov rdi, rbx
    lea rsi, [rel xxch_n_send_end]
    lea rdx, [rel cid_get_send]
    xor ecx, ecx
    call dict_add_getset ; err: a fresh dict, cannot fail
    mov rdi, rbx
    lea rsi, [rel xxch_n_recv_end]
    lea rdx, [rel cid_get_recv]
    xor ecx, ecx
    call dict_add_getset ; err: a fresh dict, cannot fail
    lea rdi, [rel xxch_channelid_type]
    call type_stamp_methods
    ; publish ChannelID into the module dict
    lea rdi, [rel xxch_n_ChannelID]
    call str_intern_cstr
    mov [rbp - XXM_8], rax
    mov rdi, r12
    mov rsi, [rbp - XXM_8]
    lea rdx, [rel xxch_channelid_type]
    call dict_set_str ; err: a fresh dict, cannot fail
    mov rdi, [rbp - XXM_8]
    call obj_decref
    lea rdi, [rel xxch_n_ChannelError]
    call str_intern_cstr
    mov [rbp - XXM_8], rax
    mov rdi, r12
    mov rsi, [rbp - XXM_8]
    mov rdx, [rel xxch_err_base]
    call dict_set_str ; err: a fresh dict, cannot fail
    mov rdi, [rbp - XXM_8]
    call obj_decref
    lea rdi, [rel xxch_n_ChannelNotFound]
    call str_intern_cstr
    mov [rbp - XXM_8], rax
    mov rdi, r12
    mov rsi, [rbp - XXM_8]
    mov rdx, [rel xxch_err_notfound]
    call dict_set_str ; err: a fresh dict, cannot fail
    mov rdi, [rbp - XXM_8]
    call obj_decref
    lea rdi, [rel xxch_n_ChannelClosed]
    call str_intern_cstr
    mov [rbp - XXM_8], rax
    mov rdi, r12
    mov rsi, [rbp - XXM_8]
    mov rdx, [rel xxch_err_closed]
    call dict_set_str ; err: a fresh dict, cannot fail
    mov rdi, [rbp - XXM_8]
    call obj_decref
    lea rdi, [rel xxch_n_ChannelEmpty]
    call str_intern_cstr
    mov [rbp - XXM_8], rax
    mov rdi, r12
    mov rsi, [rbp - XXM_8]
    mov rdx, [rel xxch_err_empty]
    call dict_set_str ; err: a fresh dict, cannot fail
    mov rdi, [rbp - XXM_8]
    call obj_decref
    lea rdi, [rel xxch_n_ChannelNotEmpty]
    call str_intern_cstr
    mov [rbp - XXM_8], rax
    mov rdi, r12
    mov rsi, [rbp - XXM_8]
    mov rdx, [rel xxch_err_notempty]
    call dict_set_str ; err: a fresh dict, cannot fail
    mov rdi, [rbp - XXM_8]
    call obj_decref
    lea rdi, [rel xxch_n_ChannelFull]
    call str_intern_cstr
    mov [rbp - XXM_8], rax
    mov rdi, r12
    mov rsi, [rbp - XXM_8]
    mov rdx, [rel xxch_err_full]
    call dict_set_str ; err: a fresh dict, cannot fail
    mov rdi, [rbp - XXM_8]
    call obj_decref
    MODULE_ADD_FUNC xxch_create, xxch_n_create
    MODULE_ADD_FUNC xxch_destroy, xxch_n_destroy
    MODULE_ADD_FUNC xxch_list_all, xxch_n_list_all
    MODULE_ADD_FUNC_KW xxch_list_interpreters, xxch_n_list_interps
    MODULE_ADD_FUNC xxch_send, xxch_n_send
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
