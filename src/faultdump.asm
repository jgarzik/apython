; Publish bounded, preformatted Python stacks during normal execution.
; A diagnostic reader pins one already-published buffer with a nonblocking
; CAS. The signal path never reads Python objects or waits on the publisher.

%include "macros.inc"
%include "object.inc"


extern code_addr2line, sys_write, sys_mmap
extern gc_collecting
extern tstate_list_head, tstate_list_lock
extern stw_stop_world, stw_start_world

FD_THREADS equ 100
FD_FRAMES equ 100
FD_CHARS equ 500
; Each frame contains two names of up to 500 characters. Non-ASCII Unicode
; can expand to ten ASCII bytes per character; allow for punctuation too.
FD_CAPACITY equ FD_FRAMES * (2 * FD_CHARS * 10 + 64) + 8

struc FaultBuffer
    .busy: resd 1
    .size: resd 1
    .line_start: resd 1       ; top frame's formatted line number
    .line_end: resd 1
    .text: resb FD_CAPACITY
    alignb 8
endstruc

struc FaultSlot
    .tid: resq 1
    .ident: resq 1
    .published: resq 1        ; 0 or 1, or -1 before the first publication
    .buffers: resq 1
endstruc

section .bss
alignb 64
fd_slots: resb FD_THREADS * FaultSlot_size

section .rodata
%macro FD_TEXT 2
%1: db %2
%1 %+ _len equ $ - %1
%endmacro

FD_TEXT fd_file, '  File "'
FD_TEXT fd_line, '", line '
FD_TEXT fd_function, ' in '
FD_TEXT fd_stack, `Stack (most recent call first):\n`
FD_TEXT fd_thread, 'Thread 0x'
FD_TEXT fd_current, 'Current thread 0x'
FD_TEXT fd_heading, ` (most recent call first):\n`
FD_TEXT fd_gc, `  Garbage-collecting\n`
FD_TEXT fd_ellipsis, `  ...\n`

fd_hex: db "0123456789abcdef"
fd_nl:  db 10
fd_thread_suffix: db "/_thread.py"
fd_thread_suffix_len equ $ - fd_thread_suffix

section .text

%macro FD_APPEND 1
    lea rsi, [rel %1]
    mov ecx, %1 %+ _len
    rep movsb
%endmacro

;; fd_is_thread_shim(rdi = PyFrame*) -> eax = 1 if frame is lib/_thread.py
;; CPython implements _thread in C, so its frames never appear in dumps.
DEF_FUNC_BARE_LOCAL fd_is_thread_shim
    mov rax, [rdi + PyFrame.code]
    test rax, rax
    jz .no
    mov rsi, [rax + PyCodeObject.co_filename]
    test rsi, rsi
    jz .no
    mov rcx, [rsi + PyStrObject.ob_size]
    cmp rcx, fd_thread_suffix_len
    jb .no
    lea rsi, [rsi + PyStrObject.data + rcx - fd_thread_suffix_len]
    lea rdi, [rel fd_thread_suffix]
    mov ecx, fd_thread_suffix_len
    repe cmpsb
    jne .no
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret
END_FUNC fd_is_thread_shim

;; faultdump_line(rdi = published frame) -> eax = source line and r10/r11 =
;; code-unit range, or all zero when unknown
DEF_FUNC_BARE_LOCAL faultdump_line
    mov rsi, [rdi + PyFrame.disp_ip]
    test rsi, rsi
    jz .unknown
    mov rdi, [rdi + PyFrame.code]
    sub rsi, rdi
    sub rsi, PyCodeObject.co_code
    shr rsi, 1
    jmp code_addr2line
.unknown:
    xor eax, eax
    xor r10d, r10d
    xor r11d, r11d
    ret
END_FUNC faultdump_line

;; fd_put_hex(rdi = write cursor, rsi = value, edx = digit count) -> rdi = end
DEF_FUNC_BARE_LOCAL fd_put_hex
    mov ecx, edx
    neg ecx
    shl ecx, 2
    shl rsi, cl
    lea r8, [rel fd_hex]
.next:
    rol rsi, 4
    mov eax, esi
    and eax, 15
    mov al, [r8 + rax]
    stosb
    dec edx
    jnz .next
    ret
END_FUNC fd_put_hex

;; fd_put_number(rdi = write cursor, esi = source line) -> rdi = end
DEF_FUNC_LOCAL fd_put_number, 16
    test esi, esi
    jz .unknown
    mov eax, esi
    mov r8d, 10
    mov r9, rbp
.next:
    xor edx, edx
    div r8d
    dec r9
    add dl, '0'
    mov [r9], dl
    test eax, eax
    jnz .next
    mov rsi, r9
    mov rcx, rbp
    sub rcx, rsi
    rep movsb
    leave
    ret
.unknown:
    mov dword [rdi], '????'
    add rdi, 4
    leave
    ret
END_FUNC fd_put_number

;; fd_put_name(rdi = cursor, rsi = immutable heap string) -> rdi = end
;; Decode the UTF-8 stored by PyStrObject and escape every non-ASCII codepoint
;; into CPython's \\x, \\u or \\U representation. End after 500 characters.
DEF_FUNC_LOCAL fd_put_name, 8
    push rbx
    push r12
    push r13
    lea r12, [rsi + PyStrObject.data]
    mov r13, [rsi + PyStrObject.ob_size]
    add r13, r12
    mov ebx, FD_CHARS
.next:
    cmp r12, r13
    jae .done
    test ebx, ebx
    jz .truncate
    dec ebx
    movzx eax, byte [r12]
    inc r12
    cmp eax, 127
    ja .decode
    je .escape
    cmp eax, 32
    jb .escape
    stosb
    jmp .next
.decode:
    ; All PyStrObjects already carry valid UTF-8 (with surrogatepass).
    mov ecx, 1
    cmp al, 0xe0
    jb .mask_two
    inc ecx
    cmp al, 0xf0
    jb .mask_three
    inc ecx
    and eax, 7
    jmp .continuation
.mask_three:
    and eax, 15
    jmp .continuation
.mask_two:
    and eax, 31
.continuation:
    cmp r12, r13
    jae .escape
    shl eax, 6
    movzx edx, byte [r12]
    inc r12
    and edx, 63
    or eax, edx
    dec ecx
    jnz .continuation
.escape:
    mov esi, eax
    mov ax, 0x785c              ; backslash and 'x'
    mov edx, 2
    cmp esi, 255
    jbe .write_escape
    mov ah, 'u'
    mov edx, 4
    cmp esi, 65535
    jbe .write_escape
    mov ah, 'U'
    mov edx, 8
.write_escape:
    stosw
    call fd_put_hex
    jmp .next
.truncate:
    mov word [rdi], '..'
    mov byte [rdi + 2], '.'
    add rdi, 3
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC fd_put_name

;; fd_slot(rdi = tstate) -> assigned slot, or 0 if all slots are occupied
DEF_FUNC_LOCAL fd_slot
    push rbx
    push r12
    mov rbx, rdi
    mov rax, [rbx + ThreadState.ts_fault_slot]
    test rax, rax
    jnz .done
    lea rdx, [rel fd_slots]
    mov ecx, FD_THREADS
.claim:
    xor eax, eax
    mov r8, -1
    lock cmpxchg [rdx + FaultSlot.tid], r8
    je .claimed
    add rdx, FaultSlot_size
    dec ecx
    jnz .claim
    xor eax, eax
.done:
    pop r12
    pop rbx
    leave
    ret
.claimed:
    mov r12, rdx
    cmp qword [r12 + FaultSlot.buffers], 0
    jne .ready
    ; Two private, anonymous buffers. Their pages are faulted in only when
    ; written, and they remain mapped for readers throughout the process.
    xor edi, edi
    mov esi, 2 * FaultBuffer_size
    mov edx, 3                 ; PROT_READ | PROT_WRITE
    mov ecx, 0x22              ; MAP_PRIVATE | MAP_ANONYMOUS
    mov r8, -1
    xor r9d, r9d
    call sys_mmap
    test rax, rax
    js .unclaim
    mov [r12 + FaultSlot.buffers], rax
.ready:
    mov qword [r12 + FaultSlot.published], -1
    mov rax, [rbx + ThreadState.ts_ident]
    mov [r12 + FaultSlot.ident], rax
    mov rax, [rbx + ThreadState.ts_native_id]
    mov [r12 + FaultSlot.tid], rax
    mov [rbx + ThreadState.ts_fault_slot], r12
    mov rax, r12
    jmp .done
.unclaim:
    mov qword [r12 + FaultSlot.tid], 0
    xor eax, eax
    jmp .done
END_FUNC fd_slot

;; faultdump_publish(rdi = thread, rsi = first frame) -> nothing
;; The thread calls this for itself, or the STW owner calls it for that thread.
;; A reader can keep an older buffer pinned across a write. In that case
;; leave the latest publication available and retry on the next dispatch.
FDP_LINE equ 8
FDP_FRAME equ 16
FDP_INDEX equ 24
FDP_IP_START equ 32
FDP_IP_END equ 40
FDP_REUSE equ 48
DEF_FUNC faultdump_publish, 56
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
.find_published:
    test r12, r12
    jz .done
    cmp qword [r12 + PyFrame.disp_ip], 0
    je .find_next
    mov rdi, r12
    call fd_is_thread_shim
    test eax, eax
    jz .published_frame
.find_next:
    mov r12, [r12 + PyFrame.prev_frame]
    jmp .find_published
.published_frame:
    mov dword [rbp - FDP_REUSE], 0
    mov rax, [r12 + PyFrame.code]
    cmp [rbx + ThreadState.ts_fault_frame], r12
    jne .decode
    cmp [rbx + ThreadState.ts_fault_code], rax
    jne .decode
    mov rdx, [r12 + PyFrame.disp_ip]
    cmp rdx, [rbx + ThreadState.ts_fault_ip_start]
    jb .decode
    cmp rdx, [rbx + ThreadState.ts_fault_ip_end]
    jb .done
.decode:
    mov rdi, r12
    call faultdump_line
    mov [rbp - FDP_LINE], eax
    mov rdx, [r12 + PyFrame.code]
    lea r10, [rdx + r10*2 + PyCodeObject.co_code]
    lea r11, [rdx + r11*2 + PyCodeObject.co_code]
    mov [rbp - FDP_IP_START], r10
    mov [rbp - FDP_IP_END], r11
    cmp [rbx + ThreadState.ts_fault_frame], r12
    jne .take
    cmp [rbx + ThreadState.ts_fault_code], rdx
    jne .take
    cmp [rbx + ThreadState.ts_fault_line], eax
    jne .same_frame
    mov [rbx + ThreadState.ts_fault_ip_start], r10
    mov [rbx + ThreadState.ts_fault_ip_end], r11
    jmp .done
.same_frame:
    mov dword [rbp - FDP_REUSE], 1
.take:
    mov rdi, rbx
    call fd_slot
    test rax, rax
    jz .done
    mov r13, rax
    mov rax, [rax + FaultSlot.published]
    test rax, rax
    js .first
    xor eax, 1
    jmp .select
.first:
    xor eax, eax
.select:
    mov [rbp - FDP_INDEX], rax
    imul rax, FaultBuffer_size
    mov r14, [r13 + FaultSlot.buffers]
    add r14, rax
    xor eax, eax
    mov edx, 1
    lock cmpxchg [r14 + FaultBuffer.busy], edx
    jne .done
    mov [rbx + ThreadState.ts_fault_frame], r12
    mov rax, [r12 + PyFrame.code]
    mov [rbx + ThreadState.ts_fault_code], rax
    mov eax, [rbp - FDP_LINE]
    mov [rbx + ThreadState.ts_fault_line], eax
    mov rax, [rbp - FDP_IP_START]
    mov [rbx + ThreadState.ts_fault_ip_start], rax
    mov rax, [rbp - FDP_IP_END]
    mov [rbx + ThreadState.ts_fault_ip_end], rax
    cmp dword [rbp - FDP_REUSE], 0
    jne .copy_stack
.rebuild:
    mov dword [r14 + FaultBuffer.line_start], 0
    mov dword [r14 + FaultBuffer.line_end], 0
    lea r15, [r14 + FaultBuffer.text]
    mov ebx, FD_FRAMES
.frame:
    cmp qword [r12 + PyFrame.disp_ip], 0
    je .advance
    mov rdi, r12
    call fd_is_thread_shim
    test eax, eax
    jnz .advance
    mov rax, [r12 + PyFrame.code]
    mov [rbp - FDP_FRAME], rax
    mov rdi, r15
    FD_APPEND fd_file
    mov rax, [rbp - FDP_FRAME]
    mov rsi, [rax + PyCodeObject.co_filename]
    call fd_put_name
    FD_APPEND fd_line
    cmp ebx, FD_FRAMES
    jne .line
    lea rax, [r14 + FaultBuffer.text]
    mov rdx, rdi
    sub rdx, rax
    mov [r14 + FaultBuffer.line_start], edx
.line:
    mov r15, rdi
    mov rdi, r12
    call faultdump_line
    mov rdi, r15
    mov esi, eax
    call fd_put_number
    cmp ebx, FD_FRAMES
    jne .function
    lea rax, [r14 + FaultBuffer.text]
    mov rdx, rdi
    sub rdx, rax
    mov [r14 + FaultBuffer.line_end], edx
.function:
    FD_APPEND fd_function
    mov rax, [rbp - FDP_FRAME]
    mov rsi, [rax + PyCodeObject.co_name]
    call fd_put_name
    mov byte [rdi], 10
    lea r15, [rdi + 1]
    dec ebx
.advance:
    mov r12, [r12 + PyFrame.prev_frame]
    test r12, r12
    jz .publish
    test ebx, ebx
    jnz .frame
    mov rdi, r15
    FD_APPEND fd_ellipsis
    mov r15, rdi
    jmp .publish
.copy_stack:
    ; The executing frame and its callers are unchanged. The previous buffer
    ; stays immutable even when a diagnostic reader has pinned it.
    mov rax, [r13 + FaultSlot.published]
    test rax, rax
    js .rebuild
    imul rax, FaultBuffer_size
    add rax, [r13 + FaultSlot.buffers]
    mov r15, rax
    mov ecx, [r15 + FaultBuffer.line_start]
    test ecx, ecx
    jz .rebuild
    lea rsi, [r15 + FaultBuffer.text]
    lea rdi, [r14 + FaultBuffer.text]
    mov [r14 + FaultBuffer.line_start], ecx
    rep movsb
    mov esi, [rbp - FDP_LINE]
    call fd_put_number
    lea rax, [r14 + FaultBuffer.text]
    mov rdx, rdi
    sub rdx, rax
    mov [r14 + FaultBuffer.line_end], edx
    mov ecx, [r15 + FaultBuffer.size]
    mov edx, [r15 + FaultBuffer.line_end]
    sub ecx, edx
    lea rsi, [r15 + rdx + FaultBuffer.text]
    rep movsb
    mov r15, rdi
.publish:
    lea rax, [r14 + FaultBuffer.text]
    sub r15, rax
    mov [r14 + FaultBuffer.size], r15d
    mov rax, [rbp - FDP_INDEX]
    mov [r13 + FaultSlot.published], rax
    mov dword [r14 + FaultBuffer.busy], 0
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC faultdump_publish

;; faultdump_thread_exit(rdi = thread) -> nothing
;; Leave the process-lifetime buffers intact for any in-progress reader.
DEF_FUNC_BARE faultdump_thread_exit
    mov rax, [rdi + ThreadState.ts_fault_slot]
    test rax, rax
    jz .done
    mov qword [rax + FaultSlot.tid], 0
    mov qword [rdi + ThreadState.ts_fault_slot], 0
.done:
    ret
END_FUNC faultdump_thread_exit

;; faultdump_after_fork() -> nothing
;; Only the forking thread survives, and no buffer pin survives in another
;; thread. Keep slots available for any future diagnostic dispatch.
DEF_FUNC_BARE faultdump_after_fork
    lea rax, [rel fd_slots]
    mov ecx, FD_THREADS
.next:
    mov qword [rax + FaultSlot.tid], 0
    mov rdx, [rax + FaultSlot.buffers]
    test rdx, rdx
    jz .advance
    mov dword [rdx + FaultBuffer.busy], 0
    mov dword [rdx + FaultBuffer_size + FaultBuffer.busy], 0
.advance:
    add rax, FaultSlot_size
    dec ecx
    jnz .next
    mov qword [gs:ThreadState.ts_fault_slot], 0
    mov qword [gs:ThreadState.ts_fault_frame], 0
    mov qword [gs:ThreadState.ts_fault_budget], 0
    ret
END_FUNC faultdump_after_fork

;; faultdump_refresh(edi = all_threads, esi = caller frames to skip) -> nothing
;; Explicit dumps also work before fatal handling has been enabled. Capture
;; other threads once at their safepoints, releasing STW before writing a fd.
DEF_FUNC faultdump_refresh
    push rbx
    push r12
    mov r12d, esi
    test edi, edi
    jz .own
    call stw_stop_world
    RT_LOCK tstate_list_lock
    mov rbx, [rel tstate_list_head]
.next:
    test rbx, rbx
    jz .resume
    cmp rbx, [gs:ThreadState.ts_self]
    je .advance
    mov qword [rbx + ThreadState.ts_fault_frame], 0
    mov rdi, rbx
    mov rsi, [rbx + ThreadState.eval_saved_r12]
    call faultdump_publish
.advance:
    mov rbx, [rbx + ThreadState.ts_next]
    jmp .next
.resume:
    RT_UNLOCK tstate_list_lock
    call stw_start_world
.own:
    mov rdi, [gs:ThreadState.ts_self]
    mov rsi, [rdi + ThreadState.eval_saved_r12]
.skip:
    test rsi, rsi
    jz .publish
    test r12d, r12d
    jz .publish
    mov rsi, [rsi + PyFrame.prev_frame]
    dec r12d
    jmp .skip
.publish:
    mov qword [rdi + ThreadState.ts_fault_frame], 0
    call faultdump_publish
    pop r12
    pop rbx
    leave
    ret
END_FUNC faultdump_refresh

;; faultdump_write(edi = fd, rsi = buffer, rdx = len) -> nothing
;; Async-signal-safe; complete a partial write, stop if the fd rejects it.
DEF_FUNC faultdump_write
    push rbx
    push r12
    mov rbx, rsi
    mov r12, rdx
.next:
    test r12, r12
    jz .done
    mov rsi, rbx
    mov rdx, r12
    call sys_write
    test rax, rax
    jle .done
    add rbx, rax
    sub r12, rax
    jmp .next
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC faultdump_write

;; fd_dump_slot(edi = fd, rsi = slot, rdx = tid, ecx = style, r8d = gc, r9d = leading blank)
;;   -> eax = 1 if printed, with style 0 = Stack, 1 = Thread, 2 = Current thread
FDS_NAME equ 88
FDS_STYLE equ 8
FDS_GC equ 16
FDS_ATTEMPTS equ 24
DEF_FUNC_LOCAL fd_dump_slot, 88
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov ebx, edi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - FDS_STYLE], ecx
    mov [rbp - FDS_GC], r8d
    mov dword [rbp - FDS_ATTEMPTS], 2
.acquire:
    mov r14, [r12 + FaultSlot.published]
    test r14, r14
    js .skip
    imul rax, r14, FaultBuffer_size
    mov r15, [r12 + FaultSlot.buffers]
    add r15, rax
    xor eax, eax
    mov edx, 1
    lock cmpxchg [r15 + FaultBuffer.busy], edx
    jne .retry
    cmp [r12 + FaultSlot.tid], r13
    jne .drop
    cmp [r12 + FaultSlot.published], r14
    jne .drop_retry
    cmp dword [r15 + FaultBuffer.size], 0
    je .drop
    test r9d, r9d
    jz .heading
    mov edi, ebx
    lea rsi, [rel fd_nl]
    mov edx, 1
    call faultdump_write
.heading:
    lea rdi, [rbp - FDS_NAME]
    cmp dword [rbp - FDS_STYLE], 0
    je .stack
    cmp dword [rbp - FDS_STYLE], 2
    je .current
    FD_APPEND fd_thread
    jmp .id
.current:
    FD_APPEND fd_current
.id:
    mov rsi, [r12 + FaultSlot.ident]
    mov edx, 16
    call fd_put_hex
    FD_APPEND fd_heading
    jmp .header
.stack:
    FD_APPEND fd_stack
.header:
    lea rsi, [rbp - FDS_NAME]
    mov rdx, rdi
    sub rdx, rsi
    mov edi, ebx
    call faultdump_write
    cmp dword [rbp - FDS_GC], 0
    je .body
    mov edi, ebx
    lea rsi, [rel fd_gc]
    mov edx, fd_gc_len
    call faultdump_write
.body:
    mov edi, ebx
    lea rsi, [r15 + FaultBuffer.text]
    mov edx, [r15 + FaultBuffer.size]
    call faultdump_write
    mov dword [r15 + FaultBuffer.busy], 0
    mov eax, 1
    jmp .done
.drop:
    mov dword [r15 + FaultBuffer.busy], 0
    jmp .skip
.drop_retry:
    mov dword [r15 + FaultBuffer.busy], 0
.retry:
    dec dword [rbp - FDS_ATTEMPTS]
    jnz .acquire
.skip:
    xor eax, eax
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC fd_dump_slot

;; faultdump_dump(edi = fd, esi = all_threads, edx = current Linux tid or 0,
;;                ecx = report GC state) -> nothing, signal-safe
FDD_CURRENT equ 8
FDD_GC equ 16
DEF_FUNC faultdump_dump, 24
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov ebx, edi
    mov r12d, edx
    mov [rbp - FDD_GC], ecx
    lea r13, [rel fd_slots]
    mov r14d, FD_THREADS
    xor r15d, r15d
    mov qword [rbp - FDD_CURRENT], 0
    test esi, esi
    jz .find_local
.next:
    mov rdx, [r13 + FaultSlot.tid]
    test rdx, rdx
    jle .advance
    cmp rdx, r12
    jne .other
    mov [rbp - FDD_CURRENT], r13
    jmp .advance
.other:
    mov edi, ebx
    mov rsi, r13
    mov ecx, 1
    xor r8d, r8d
    mov r9d, r15d
    call fd_dump_slot
    or r15d, eax
.advance:
    add r13, FaultSlot_size
    dec r14d
    jnz .next
    mov r13, [rbp - FDD_CURRENT]
    test r13, r13
    jz .done
    mov ecx, 2
    jmp .local
.find_local:
    cmp [r13 + FaultSlot.tid], r12
    je .stack
    add r13, FaultSlot_size
    dec r14d
    jnz .find_local
    jmp .done
.stack:
    xor ecx, ecx
.local:
    mov edi, ebx
    mov rsi, r13
    mov edx, r12d
    mov r8d, [rbp - FDD_GC]
    and r8, [rel gc_collecting]
    mov r9d, r15d
    call fd_dump_slot
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC faultdump_dump

;; fd_dump_live_current(edi = fd, esi = style, edx = gc, ecx = leading_blank)
;;   -> eax = 1 if printed, with style 0 = Stack, 2 = Current thread
;; Async-signal-safe: walks the interrupted thread's own frozen frame chain
;; and formats one frame at a time into a bounded stack buffer.
FDL_BUF_CAP equ 10112           ; >= 2 * FD_CHARS * 10 + 64 (10064), 16-aligned
FDL_STYLE   equ 8
FDL_GC      equ 16
FDL_CODE    equ 24
FDL_BUF     equ 24 + FDL_BUF_CAP
FDL_FRAME   equ FDL_BUF         ; 10136 + 5 pushes (40) = 10176, 16-aligned
DEF_FUNC_LOCAL fd_dump_live_current, FDL_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov ebx, edi                ; fd
    mov [rbp - FDL_STYLE], esi
    mov [rbp - FDL_GC], edx
    mov r14d, ecx               ; leading_blank

    mov r12, [gs:ThreadState.eval_saved_r12]
.find_first:
    test r12, r12
    jz .skip
    cmp qword [r12 + PyFrame.disp_ip], 0
    je .find_next
    mov rdi, r12
    call fd_is_thread_shim
    test eax, eax
    jz .have_frame
.find_next:
    mov r12, [r12 + PyFrame.prev_frame]
    jmp .find_first

.have_frame:
    test r14d, r14d
    jz .heading
    mov edi, ebx
    lea rsi, [rel fd_nl]
    mov edx, 1
    call faultdump_write
.heading:
    lea rdi, [rbp - FDL_BUF]
    cmp dword [rbp - FDL_STYLE], 0
    je .h_stack
    FD_APPEND fd_current
    mov rsi, [gs:ThreadState.ts_ident]
    mov edx, 16
    call fd_put_hex
    FD_APPEND fd_heading
    jmp .h_write
.h_stack:
    FD_APPEND fd_stack
.h_write:
    lea rsi, [rbp - FDL_BUF]
    mov rdx, rdi
    sub rdx, rsi
    mov edi, ebx
    call faultdump_write

    cmp dword [rbp - FDL_GC], 0
    je .frames
    mov edi, ebx
    lea rsi, [rel fd_gc]
    mov edx, fd_gc_len
    call faultdump_write

.frames:
    mov r13d, FD_FRAMES
.frame:
    cmp qword [r12 + PyFrame.disp_ip], 0
    je .advance
    mov rdi, r12
    call fd_is_thread_shim
    test eax, eax
    jnz .advance
    mov rax, [r12 + PyFrame.code]
    test rax, rax
    jz .advance
    mov [rbp - FDL_CODE], rax
    lea rdi, [rbp - FDL_BUF]
    FD_APPEND fd_file
    mov rax, [rbp - FDL_CODE]
    mov rsi, [rax + PyCodeObject.co_filename]
    test rsi, rsi
    jz .no_file
    call fd_put_name
.no_file:
    FD_APPEND fd_line
    mov r15, rdi
    mov rdi, r12
    call faultdump_line
    mov rdi, r15
    mov esi, eax
    call fd_put_number
    FD_APPEND fd_function
    mov rax, [rbp - FDL_CODE]
    mov rsi, [rax + PyCodeObject.co_name]
    test rsi, rsi
    jz .no_name
    call fd_put_name
.no_name:
    mov byte [rdi], 10
    inc rdi
    lea rsi, [rbp - FDL_BUF]
    mov rdx, rdi
    sub rdx, rsi
    mov edi, ebx
    call faultdump_write
    dec r13d
.advance:
    mov r12, [r12 + PyFrame.prev_frame]
    test r12, r12
    jz .printed
    test r13d, r13d
    jnz .frame
    mov edi, ebx
    lea rsi, [rel fd_ellipsis]
    mov edx, fd_ellipsis_len
    call faultdump_write
.printed:
    mov eax, 1
    jmp .done
.skip:
    xor eax, eax
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC fd_dump_live_current

;; faultdump_dump_signal(edi = fd, esi = all_threads, edx = current Linux tid,
;;                       ecx = report GC state) -> nothing, signal-safe
;; Dumps other threads from their published FaultSlots (when all_threads != 0),
;; then dumps the interrupted current thread directly from its live frame chain.
FDDS_GC    equ 8
FDDS_FRAME equ 24               ; + 5 pushes = 64, 16-aligned
DEF_FUNC faultdump_dump_signal, FDDS_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov ebx, edi                ; fd
    mov r12d, edx               ; current tid
    mov [rbp - FDDS_GC], ecx
    xor r15d, r15d              ; printed_any
    test esi, esi
    jz .local_only
    lea r13, [rel fd_slots]
    mov r14d, FD_THREADS
.next:
    mov rdx, [r13 + FaultSlot.tid]
    test rdx, rdx
    jle .advance
    cmp rdx, r12
    je .advance
    mov edi, ebx
    mov rsi, r13
    mov ecx, 1
    xor r8d, r8d
    mov r9d, r15d
    call fd_dump_slot
    or r15d, eax
.advance:
    add r13, FaultSlot_size
    dec r14d
    jnz .next
    mov esi, 2                  ; Current thread 0x...
    jmp .local
.local_only:
    xor esi, esi                ; Stack (most recent call first):
.local:
    mov edi, ebx
    mov edx, [rbp - FDDS_GC]
    and rdx, [rel gc_collecting]
    mov ecx, r15d
    call fd_dump_live_current
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC faultdump_dump_signal
