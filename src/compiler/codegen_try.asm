; codegen_try.asm - try, except, except*, finally, with, and await
;
; One file because they are one unwinder.  `except*` is an arm of cg_s_try;
; `async with` is cg_s_with calling the await/send loop; and leaving any of
; these blocks early has to emit its cleanup under the *enclosing* handler's
; stamp, which is why the block stack records it.
;
; CG_ESTAR_MARK is written by the except* codegen and compared by the try
; codegen; keeping both in this file ensures they share the single definition.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"
%include "compiler.inc"

extern comp_error_node
extern sym_at
extern ast_at
extern ast_child
extern ast_obj_at
extern cg_block
extern cg_body
extern cg_emit
extern cg_emit_jump
extern cg_expr
extern cg_label_bind
extern cg_label_new
extern cg_nameop
extern cg_pop_handler
extern cg_push_handler
extern cg_store
extern cg_error

extern buf_push_ptr
extern cg_const

extern ap_free
extern ap_malloc
extern ap_memcpy

extern cg_set_loc

; The finally stack holds AST node indices.  A `with` statement that is open
; is its node tagged CG_WITH_TAG -- or CG_AWITH_TAG for an `async with`, whose
; __exit__ call has to be awaited.  The unwind action is the call to __exit__,
; made at the statement's location as compiler_unwind_fblock makes it, so the
; node goes with the tag.  The fixed marks below all have both tag bits set
; and are tested first.
CG_WITH_TAG       equ 0x40000000
CG_AWITH_TAG      equ 0x60000000
CG_WITH_KIND_MASK equ 0x60000000
CG_WITH_NODE_MASK equ 0x1fffffff
; An `except*` clause body.  Nothing may leave one early: the unwinding would
; have to reconstruct a partly-matched exception group, and Python does not
; define what that means, so CPython rejects the attempt outright.
CG_ESTAR_MARK equ 0x7ffffffd
; The exception-path copy of a finally body runs with the two words
; PUSH_EXC_INFO left on the stack -- the previous exception state, then the
; exception itself.  Leaving the clause early has to take them down, and the
; block stack is the only place that knows they are there.  CPython records the
; same thing as a FINALLY_END fblock.
CG_FINEND_MARK equ 0x7ffffffc
; A duplicated finally body emitted with a pending return value underneath it.
; A `break`, `continue` or `return` written inside that body discards the value
; on its way out -- CPython's POP_VALUE fblock.
CG_POPVAL_MARK equ 0x7ffffffb

; --- Named frame-layout constants ---
CT2_LINE  equ 32
CT2_END   equ 40
CT2_EXC   equ 48
CT2_CLEAN equ 56
CT2_I     equ 64
CT2_N     equ 72
CT2_NEXT  equ 80
CT2_H     equ 88
CT2_FIN   equ 96
CT2_FRAME equ 104          ; + 3 pushes = 128

section .text

;; ============================================================================
;; cg_finally_push(rdi = CompUnit *u, esi = uint32_t block) -> nothing
;; Push onto the stack of finally bodies a `return`, `break` or `continue` has
;; to run on its way out.
;; ============================================================================
DEF_FUNC_LOCAL cg_finally_push, 16
    ; Each entry also carries the handler that was current when the block was
    ; entered.  Leaving the block early has to emit its cleanup *outside* its
    ; own protected region -- that is what leaving it means -- and without a
    ; record of which region that was, the __exit__ call a `return` emits sat
    ; inside the with's own handler.  An exception from it then entered
    ; PUSH_EXC_INFO with a stack the region's recorded depth did not describe.
    mov edx, [rdi + CompUnit.cur_handler]
    cmp edx, -1
    je .fp_no_parent
    mov rax, [rdi + CompUnit.handlers + Buf.data]
    movsxd rcx, edx
    imul rcx, rcx, Handler_size
    mov edx, [rax + rcx + Handler.parent]
.fp_no_parent:
    shl rdx, 32
    or rsi, rdx
    inc dword [rdi + CompUnit.nblocks]
    lea rdi, [rdi + CompUnit.finallys]
    call buf_push_ptr
    leave
    ret
END_FUNC cg_finally_push

;; ============================================================================
;; cg_finally_pop(rdi = CompUnit *u) -> nothing
;; Pop the top entry from u->finallys.
;; ============================================================================
DEF_FUNC_BARE_LOCAL cg_finally_pop
    dec qword [rdi + CompUnit.finallys + Buf.len]
    dec dword [rdi + CompUnit.nblocks]
    ret
END_FUNC cg_finally_pop

;; ============================================================================
;; cg_finally_push_here(rdi = CompUnit *u, esi = uint32_t block) -> nothing
;; As cg_finally_push, but stamps the entry with the handler that is current
;; *now* rather than with its parent.
;;
;; cg_finally_push takes the parent because leaving a block early has to emit
;; its cleanup outside the block's own protected region.  The POP_VALUE
;; sentinel is not a protected region: cg_unwind_finallys pushes it around a
;; finally body it is already emitting under the enclosing handler, so taking
;; the parent again would put the two instructions one region too far out.
;; ============================================================================
DEF_FUNC_LOCAL cg_finally_push_here, 16
    mov edx, [rdi + CompUnit.cur_handler]
    shl rdx, 32
    or rsi, rdx
    inc dword [rdi + CompUnit.nblocks]
    lea rdi, [rdi + CompUnit.finallys]
    call buf_push_ptr
    leave
    ret
END_FUNC cg_finally_push_here

;; ============================================================================
;; cg_unwind_finallys(Comp *c, CompUnit *u, uint64_t down_to, int value_on_top)
;;   -> 1 ok, 0 error
;;
;; Emit the finally bodies between the current depth and `down_to`, innermost
;; first.  This is why `return` inside a try/finally runs the finally clause:
;; the body is duplicated ahead of the return rather than jumped to.
;;
;; `value_on_top` says whether a return value is sitting above the with-blocks'
;; __exit__ functions.  It is, for `return expr`, and the call has to reach past
;; it -- hence the SWAP.
;; ============================================================================
UF_DOWN  equ 24
UF_I     equ 32
UF_VAL   equ 40
UF_ASYNC equ 48
UF_NODE  equ 56
UF_SAVE  equ 64           ; cur_handler on entry, restored on the way out
UF_J     equ 72           ; loops still to leave
UF_POPL  equ 80           ; whether loop iterators come off too
UF_NPOP  equ 88
UF_KEEP  equ 96           ; the slice of the block stack a finally body may
UF_NSAVE equ 104          ; overwrite, and its size in bytes
UF_BLK   equ 112          ; the finally block's node, across the save
UF_RES   equ 120          ; cg_block's result, across the restore
UF_WNODE equ 128          ; a with statement's node, then its line
UF_WLOC  equ 144          ; 16 bytes: the location to put back after it
UF_TMP   equ 152          ; a temporary held across a call
UF_BLOCKS equ 160         ; .nblocks on entry, restored on the way out
UF_LKEEP equ 168          ; the same for the loops already left
UF_LSAVE equ 176
UF_FRAME equ 184          ; + 3 pushes = 208, 16-aligned
DEF_FUNC cg_unwind_finallys, UF_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov [rbp - UF_DOWN], rdx
    mov [rbp - UF_VAL], rcx
    mov [rbp - UF_POPL], r8
    mov rax, [r12 + CompUnit.loops + Buf.len]
    mov [rbp - UF_J], rax
    mov eax, [r12 + CompUnit.cur_handler]
    mov [rbp - UF_SAVE], rax
    mov eax, [r12 + CompUnit.nblocks]
    mov [rbp - UF_BLOCKS], rax
    mov rax, [r12 + CompUnit.finallys + Buf.len]
    mov [rbp - UF_I], rax
.loop:
    ; A loop entered when the block stack was at least this high sits inside
    ; everything still to unwind, so its iterator comes off first.  A `return`
    ; leaves every enclosing loop; a `break` or `continue` leaves only the one
    ; it names, whose own items its emitter pops itself.  Without this, a
    ; `return` inside `with: for:` called the loop's iterator as if it were
    ; __exit__.
    cmp qword [rbp - UF_POPL], 0
    je .no_loop_pop
.loop_pop:
    mov rax, [rbp - UF_J]
    test rax, rax
    jz .no_loop_pop
    dec rax
    mov rcx, [r12 + CompUnit.loops + Buf.data]
    imul rdx, rax, LoopFrame_size
    mov edx, [rcx + rdx + LoopFrame.fdepth]
    cmp rdx, [rbp - UF_I]
    jb .no_loop_pop
    mov [rbp - UF_J], rax
    mov rcx, [r12 + CompUnit.loops + Buf.data]
    imul rdx, rax, LoopFrame_size
    mov edx, [rcx + rdx + LoopFrame.npop]
    mov [rbp - UF_NPOP], rdx
.npop_loop:
    cmp qword [rbp - UF_NPOP], 0
    je .loop_pop
    ; With a value on top the item to discard is underneath it, so lift it
    ; out of the way first -- the same SWAP CPython emits here.
    cmp qword [rbp - UF_VAL], 0
    je .npop_no_swap
    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 2
    xor ecx, ecx
    call cg_emit
.npop_no_swap:
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    dec qword [rbp - UF_NPOP]
    jmp .npop_loop
.no_loop_pop:

    mov rax, [rbp - UF_I]
    cmp rax, [rbp - UF_DOWN]
    jbe .done
    dec rax
    mov [rbp - UF_I], rax
    mov rdx, [r12 + CompUnit.finallys + Buf.data]
    mov rdx, [rdx + rax*8]
    ; The high half is the region enclosing this block.  Emitting the cleanup
    ; there is what puts it outside the block's own region, exactly as
    ; CPython's exception table has it.
    mov rax, rdx
    shr rax, 32
    mov [r12 + CompUnit.cur_handler], eax
    mov edx, edx                        ; the block, in the low half
    test edx, edx
    jz .loop
    ; A `with` registers itself here too, as a sentinel: leaving it early has
    ; to call __exit__ for the same reason leaving a try/finally has to run the
    ; finally body.
    cmp edx, CG_ESTAR_MARK
    je .in_except_star
    cmp edx, CG_FINEND_MARK
    je .a_finally_end
    cmp edx, CG_POPVAL_MARK
    je .a_pop_value
    mov eax, edx
    and eax, CG_WITH_KIND_MASK
    xor r8d, r8d
    cmp eax, CG_WITH_TAG
    je .a_with
    mov r8d, 1
    cmp eax, CG_AWITH_TAG
    je .a_with
    ; An except clause registers its own handler node.  Leaving one early has
    ; to pop the exception state and unbind the name, or the exception stays
    ; "being handled" for the rest of the process -- which the interpreter
    ; reports as an unhandled exception at exit, long after the return.
    mov [rbp - UF_TMP], rdx
    mov rdi, rbx
    mov rsi, rdx
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    mov rdx, [rbp - UF_TMP]
    cmp ecx, AST_HANDLER
    je .an_except
    jmp .a_finally
.a_with:
    mov [rbp - UF_ASYNC], r8
    and edx, CG_WITH_NODE_MASK
    mov [rbp - UF_WNODE], rdx
    ; Everything this emits is at the with statement's location, which is
    ; the line a trace reports for leaving the block.
    mov eax, [r12 + CompUnit.curline]
    mov [rbp - UF_WLOC], eax
    mov eax, [r12 + CompUnit.curend]
    mov [rbp - UF_WLOC + 4], eax
    mov eax, [r12 + CompUnit.curcol]
    mov [rbp - UF_WLOC + 8], eax
    mov eax, [r12 + CompUnit.curendcol]
    mov [rbp - UF_WLOC + 12], eax
    mov rdi, rbx
    mov rsi, r12
    call cg_set_loc
    mov rdi, rbx
    mov rsi, [rbp - UF_WNODE]
    call ast_at
    mov eax, [rax + AstNode.lineno]
    mov [rbp - UF_WNODE], rax           ; the line, from here on
    ; With a return value above the __exit__ function, lift the function back
    ; to the top so the call can reach it, and the value lands beneath the
    ; result that POP_TOP then discards.
    cmp qword [rbp - UF_VAL], 0
    je .no_swap
    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 2
    mov rcx, [rbp - UF_WNODE]
    call cg_emit
.no_swap:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - UF_WNODE]
    mov rcx, [rbp - UF_ASYNC]
    call cg_call_exit_none
    mov ecx, [rbp - UF_WLOC]
    mov [r12 + CompUnit.curline], ecx
    mov ecx, [rbp - UF_WLOC + 4]
    mov [r12 + CompUnit.curend], ecx
    mov ecx, [rbp - UF_WLOC + 8]
    mov [r12 + CompUnit.curcol], ecx
    mov ecx, [rbp - UF_WLOC + 12]
    mov [r12 + CompUnit.curendcol], ecx
    test eax, eax
    jz .fail
    jmp .loop
.in_except_star:
    mov rdi, rbx
    CSTRING rsi, "'break', 'continue' and 'return' cannot appear in an except* block"
    call cg_error
    jmp .fail

.a_finally_end:
    ; PUSH_EXC_INFO left the previous exception state, then the exception, on
    ; the stack.  Drop the exception and restore the state; with a return value
    ; on top, each of those has to reach past it, which is the pair of SWAPs
    ; CPython's FINALLY_END fblock emits.
    cmp qword [rbp - UF_VAL], 0
    je .fe_no_swap1
    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 2
    xor ecx, ecx
    call cg_emit
.fe_no_swap1:
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    cmp qword [rbp - UF_VAL], 0
    je .fe_no_swap2
    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 2
    xor ecx, ecx
    call cg_emit
.fe_no_swap2:
    mov rdi, r12
    mov esi, OP_POP_EXCEPT
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    or byte [rax + Instr.flags], IF_NOLINE
    jmp .loop

.a_pop_value:
    ; A return value is pending underneath this copy of the finally body, and
    ; a break, continue or return inside the body discards it on the way out.
    ; With a value of its own on top, lift that out of the way first.
    cmp qword [rbp - UF_VAL], 0
    je .pv_no_swap
    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 2
    xor ecx, ecx
    call cg_emit
.pv_no_swap:
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    jmp .loop

.an_except:
    ; The return value sits above the exception state PUSH_EXC_INFO left, so
    ; it has to be lifted out of the way before POP_EXCEPT reaches it.
    mov [rbp - UF_NODE], rdx
    cmp qword [rbp - UF_VAL], 0
    je .exc_no_swap
    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 2
    xor ecx, ecx
    call cg_emit
.exc_no_swap:
    mov rdi, r12
    mov esi, OP_POP_EXCEPT
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    or byte [rax + Instr.flags], IF_NOLINE
    mov rdi, rbx
    mov rsi, [rbp - UF_NODE]
    call ast_at
    mov ecx, [rax + AstNode.b]          ; the bound name, if any
    test ecx, ecx
    jz .loop
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rcx
    xor ecx, ecx
    call cg_clear_exc_name
    test eax, eax
    jz .fail
    jmp .loop

.a_finally:
    ; While emitting the finally body, it is no longer one of the blocks a
    ; nested return has to unwind -- otherwise a `return` inside a `finally`
    ; would emit that same body again, forever.
    ;
    ; Everything from this index up is a block the caller has NOT left, and the
    ; body about to be emitted can open blocks of its own.  buf_push_ptr writes
    ; at data[len], so those land at exactly these indices and overwrite them;
    ; putting the length back afterwards does not put the entries back.  The
    ; next unwind then read a with-mark where a finally node had been and
    ; called the return value as if it were __exit__.  CPython keeps its one
    ; fblock on the C stack and recurses, so the entries above it are safe by
    ; construction; this is a loop, so it keeps the whole slice itself.
    mov [rbp - UF_BLK], rdx
    mov rax, [r12 + CompUnit.finallys + Buf.len]
    mov r13, rax
    sub rax, [rbp - UF_I]
    shl rax, 3                          ; entries are 8 bytes, and never zero
    mov [rbp - UF_NSAVE], rax           ; of them: UF_I was decremented off len
    mov rdi, rax
    call ap_malloc                      ; fatal on OOM, so no failure path
    mov [rbp - UF_KEEP], rax
    mov rdi, rax
    mov rsi, [r12 + CompUnit.finallys + Buf.data]
    mov rax, [rbp - UF_I]
    lea rsi, [rsi + rax*8]
    mov rdx, [rbp - UF_NSAVE]
    call ap_memcpy

    mov rax, [rbp - UF_I]
    mov [r12 + CompUnit.finallys + Buf.len], rax

    ; The loops whose iterators came off above are left too.  A `return` in the
    ; body would pop them again, and a `break` or `continue` would name one.
    mov qword [rbp - UF_LSAVE], 0
    mov rdi, [r12 + CompUnit.loops + Buf.len]
    sub rdi, [rbp - UF_J]
    jz .fin_no_loops
    imul rdi, rdi, LoopFrame_size
    mov [rbp - UF_LSAVE], rdi
    call ap_malloc
    mov [rbp - UF_LKEEP], rax
    mov rdi, rax
    imul rsi, [rbp - UF_J], LoopFrame_size
    add rsi, [r12 + CompUnit.loops + Buf.data]
    mov rdx, [rbp - UF_LSAVE]
    call ap_memcpy
    mov rax, [rbp - UF_J]
    mov [r12 + CompUnit.loops + Buf.len], rax
.fin_no_loops:

    ; With a return value pending underneath, a break, continue or return
    ; inside this copy of the body has to discard it -- CPython's POP_VALUE.
    cmp qword [rbp - UF_VAL], 0
    je .fin_no_popval
    mov rdi, r12
    mov esi, CG_POPVAL_MARK
    call cg_finally_push_here
.fin_no_popval:
    ; The blocks being left are closed.  Which of the rest are still open is not
    ; worth working out: the copy of this body on the exceptional path is at
    ; least as deep, and finds a nest too deep.
    mov dword [r12 + CompUnit.nblocks], 0

    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - UF_BLK]
    call cg_block
    mov [rbp - UF_RES], rax

    mov [r12 + CompUnit.finallys + Buf.len], r13
    ; Re-read Buf.data: the body's own blocks can have grown the array, and the
    ; pointer captured before cg_block would be the freed one.
    mov rdi, [r12 + CompUnit.finallys + Buf.data]
    mov rax, [rbp - UF_I]
    lea rdi, [rdi + rax*8]
    mov rsi, [rbp - UF_KEEP]
    mov rdx, [rbp - UF_NSAVE]
    call ap_memcpy
    mov rdi, [rbp - UF_KEEP]
    call ap_free

    cmp qword [rbp - UF_LSAVE], 0
    je .fin_loops_back
    imul rdi, [rbp - UF_J], LoopFrame_size
    add rdi, [r12 + CompUnit.loops + Buf.data]
    mov rsi, [rbp - UF_LKEEP]
    mov rdx, [rbp - UF_LSAVE]
    call ap_memcpy
    mov rax, [rbp - UF_LSAVE]
    xor edx, edx
    mov ecx, LoopFrame_size
    div rcx
    add [r12 + CompUnit.loops + Buf.len], rax
    mov rdi, [rbp - UF_LKEEP]
    call ap_free
.fin_loops_back:

    ; .fail returns whatever rax holds, and ap_free left it undefined.
    cmp qword [rbp - UF_RES], 0
    jne .loop
    xor eax, eax
    jmp .fail
.done:
    mov eax, 1
.fail:
    ; The caller carries on emitting inside the blocks it has not left.
    mov [rbp - UF_TMP], rax
    mov rax, [rbp - UF_SAVE]
    mov [r12 + CompUnit.cur_handler], eax
    mov rax, [rbp - UF_BLOCKS]
    mov [r12 + CompUnit.nblocks], eax
    mov rax, [rbp - UF_TMP]
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_unwind_finallys

;; ============================================================================
;; cg_s_try - try / except / else / finally
;;
;; A finally clause wraps everything, including the except clauses: an
;; exception raised inside a handler still runs the finally body.  So the
;; outermost protected region is the finally's, and the try-body's sits inside
;; it.
;;
;;     [push finally handler]
;;       push body handler -> L_exc
;;       <body>
;;       pop
;;       <else>
;;       JUMP_FORWARD L_end
;;     L_exc:
;;       PUSH_EXC_INFO
;;       push handler -> L_clean, lasti
;;       for each clause: <type>; CHECK_EXC_MATCH; POP_JUMP_IF_FALSE L_next
;;                        <bind>; <body>; POP_EXCEPT; JUMP_FORWARD L_end
;;       RERAISE 0
;;       pop
;;     L_clean: COPY 3; POP_EXCEPT; RERAISE 1
;;     L_end:
;;     [pop finally handler; <finally>; JUMP L_done
;;      L_fexc: PUSH_EXC_INFO; <finally>; RERAISE 0
;;      L_fclean: COPY 3; POP_EXCEPT; RERAISE 1
;;      L_done:]
;; ============================================================================
DEF_FUNC cg_s_try, CT2_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CT2_LINE], rcx
    mov ecx, [rax + AstNode.c]
    mov [rbp - CT2_FIN], rcx

    mov rdi, r12
    call cg_label_new
    mov [rbp - CT2_END], rax

    ; --- the finally region, if there is one ---
    cmp qword [rbp - CT2_FIN], 0
    je .no_finally_setup
    mov rdi, r12
    call cg_label_new
    mov [rbp - CT2_H], rax              ; L_fexc
    mov rdi, r12
    mov rsi, rax
    xor edx, edx                        ; lasti = 0
    call cg_push_handler
    mov rdi, r12
    mov rsi, [rbp - CT2_FIN]
    call cg_finally_push
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_check_blocks
    test eax, eax
    jz .fail
.no_finally_setup:

    ; --- the try body ---
    ; Only install a handler for the body when there is an except clause to
    ; run.  A bare try/finally must let the exception reach whatever encloses
    ; it; catching it here would drop it into the finally's normal path and
    ; swallow it.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.a]
    mov [rbp - CT2_EXC], rcx
    test ecx, ecx
    jz .no_body_handler
    mov rdi, r12
    call cg_label_new
    mov [rbp - CT2_EXC], rax
    mov rdi, r12
    mov rsi, rax
    xor edx, edx
    call cg_push_handler
    inc dword [r12 + CompUnit.nblocks]
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_check_blocks
    test eax, eax
    jz .fail
.no_body_handler:

    mov rdi, r12
    mov esi, OP_NOP
    xor edx, edx
    mov rcx, [rbp - CT2_LINE]
    call cg_emit

    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_body
    test eax, eax
    jz .fail
    cmp qword [rbp - CT2_EXC], 0
    jz .no_body_pop
    mov rdi, r12
    call cg_pop_handler
    dec dword [r12 + CompUnit.nblocks]
.no_body_pop:

    ; --- else, which runs only when the body did not raise ---
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.b]
    mov rdi, rbx
    mov rsi, r12
    call cg_block
    test eax, eax
    jz .fail

    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, [rbp - CT2_END]
    xor ecx, ecx                        ; synthetic jump: NO_LINE
    call cg_emit_jump

    ; --- the handlers ---
    cmp qword [rbp - CT2_EXC], 0
    jz .no_clauses
    mov rdi, r12
    mov rsi, [rbp - CT2_EXC]
    call cg_label_bind
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, [rbp - CT2_END]
    inc dword [r12 + CompUnit.nblocks]  ; the handlers as a group
    call cg_except_clauses
    dec dword [r12 + CompUnit.nblocks]
    test eax, eax
    jz .fail
.no_clauses:

    mov rdi, r12
    mov rsi, [rbp - CT2_END]
    call cg_label_bind

    ; --- the finally body, on both paths ---
    cmp qword [rbp - CT2_FIN], 0
    je .done
    mov rdi, r12
    call cg_finally_pop
    mov rdi, r12
    call cg_pop_handler

    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CT2_FIN]
    call cg_block
    test eax, eax
    jz .fail
    mov rdi, r12
    call cg_label_new
    mov [rbp - CT2_NEXT], rax           ; L_done
    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, rax
    xor ecx, ecx                        ; synthetic jump: NO_LINE
    call cg_emit_jump

    mov rdi, r12
    mov rsi, [rbp - CT2_H]
    call cg_label_bind
    mov rdi, r12
    call cg_label_new
    mov [rbp - CT2_CLEAN], rax
    mov rdi, r12
    mov rsi, rax
    mov edx, 1                          ; lasti
    call cg_push_handler
    mov rdi, r12
    mov esi, OP_PUSH_EXC_INFO
    xor edx, edx
    xor ecx, ecx                        ; synthetic handler entry: NO_LINE
    call cg_emit

    ; The exception state PUSH_EXC_INFO just pushed is live for the whole of
    ; this copy of the finally body.  A `return`, `break` or `continue` written
    ; inside the clause leaves through cg_unwind_finallys, which has no other
    ; way to know the two words are there: without this the value stack kept
    ; prev_exc and exc, and the exception stayed "being handled" long past the
    ; return -- reported as unhandled at process exit.
    mov rdi, r12
    mov esi, CG_FINEND_MARK
    call cg_finally_push

    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CT2_FIN]
    call cg_block
    mov [rbp - CT2_I], rax
    mov rdi, r12
    call cg_finally_pop
    mov rax, [rbp - CT2_I]
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_RERAISE
    xor edx, edx
    xor ecx, ecx                        ; synthetic finally reraise: NO_LINE
    call cg_emit
    mov rdi, r12
    call cg_pop_handler

    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CT2_CLEAN]
    mov rcx, [rbp - CT2_LINE]
    call cg_exc_cleanup
    mov rdi, r12
    mov rsi, [rbp - CT2_NEXT]
    call cg_label_bind
.done:
    mov eax, 1
    jmp .ret
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_s_try

;; ============================================================================
;; cg_exc_cleanup(Comp *c, CompUnit *u, uint64_t label, int line) -> eax = 1
;; The three instructions every protected handler falls back to: restore the
;; previous exception state and re-raise.
;; ============================================================================
XC_LABEL equ 16
XC_LINE  equ 24
XC_FRAME equ 32           ; + 2 pushes = 48
DEF_FUNC_LOCAL cg_exc_cleanup, XC_FRAME
    push rbx
    push r12
    mov rbx, rsi
    mov [rbp - XC_LABEL], rdx
    mov [rbp - XC_LINE], rcx
    mov rdi, rbx
    mov rsi, rdx
    call cg_label_bind
    mov rdi, rbx
    mov esi, OP_COPY
    mov edx, 3
    xor ecx, ecx
    call cg_emit
    mov rdi, rbx
    mov esi, OP_POP_EXCEPT
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    mov rdi, rbx
    mov esi, OP_RERAISE
    mov edx, 1
    xor ecx, ecx
    call cg_emit
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_exc_cleanup

;; ============================================================================
;; cg_except_clauses(Comp *c, CompUnit *u, uint32_t try, uint64_t end)
;;   -> 1 ok, 0 error
;;
;; Entered with the exception on the stack.  Each clause tests its type and
;; either handles it or falls through to the next; falling off the end
;; re-raises, which is what makes an unmatched exception propagate.
;; ============================================================================
DEF_FUNC_LOCAL cg_except_clauses, CT2_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - CT2_END], rcx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CT2_LINE], rcx
    mov ecx, [rax + AstNode.a]          ; the block of clauses
    mov [rbp - CT2_H], rcx
    cmp qword [rbp - CT2_H], 0
    je .no_handlers

    ; `except*` shares nothing with this but the clause nodes.
    cmp byte [rax + AstNode.subkind], 0
    je .plain
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, [rbp - CT2_END]
    call cg_except_star_clauses
    jmp .ret
.plain:

    mov rdi, r12
    call cg_label_new
    mov [rbp - CT2_CLEAN], rax
    mov rdi, r12
    mov rsi, rax
    mov edx, 1
    call cg_push_handler
    mov rdi, r12
    mov esi, OP_PUSH_EXC_INFO
    xor edx, edx
    xor ecx, ecx                        ; synthetic handler entry: NO_LINE
    call cg_emit

    mov rdi, rbx
    mov rsi, [rbp - CT2_H]
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CT2_N], rcx
    mov qword [rbp - CT2_I], 0
    mov qword [rbp - CT2_LINE], 0
.clause_loop:
    mov rax, [rbp - CT2_I]
    cmp rax, [rbp - CT2_N]
    jae .exhausted
    mov rdi, rbx
    mov rsi, [rbp - CT2_H]
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CT2_I]
    mov rdi, rbx
    call ast_child
    mov [rbp - CT2_NEXT], rax
    ; Track the last except clause's header line for the trailing RERAISE (PEP 626)
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CT2_LINE], rcx
    cmp dword [rax + AstNode.a], 0
    jne .typed
    mov rcx, [rbp - CT2_I]
    inc rcx
    cmp rcx, [rbp - CT2_N]
    jne .not_last
.typed:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CT2_NEXT]
    mov rcx, [rbp - CT2_END]
    call cg_one_except
    test eax, eax
    jz .fail
    inc qword [rbp - CT2_I]
    jmp .clause_loop

.not_last:
    mov rdi, rbx
    mov rsi, [rbp - CT2_NEXT]
    CSTRING rdx, "default 'except:' must be last"
    call comp_error_node
    jmp .ret

.exhausted:
    ; No clause matched: re-raise at the last except header's full span (PEP 626).
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CT2_NEXT]
    call cg_set_loc
    mov rdi, r12
    mov esi, OP_RERAISE
    xor edx, edx
    mov rcx, [rbp - CT2_LINE]
    call cg_emit
    mov rdi, r12
    call cg_pop_handler
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CT2_CLEAN]
    xor ecx, ecx
    call cg_exc_cleanup
.no_handlers:
    mov eax, 1
    jmp .ret
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_except_clauses

;; ============================================================================
;; cg_one_except(Comp *c, CompUnit *u, uint32_t handler, uint64_t end)
;;   -> eax = 1 ok, 0 error
;;
;; `except E as e` binds e for the clause and then deletes it, because Python
;; does not let the name outlive the handler -- and the deletion has to happen
;; on the exceptional path too, which is the inner region here.
;; ============================================================================
OE_OLDL  equ 8
OE_END   equ 32
OE_NEXT  equ 40
OE_LINE  equ 48
OE_NAME  equ 56
OE_DEL   equ 64
OE_RES   equ 72           ; cg_body's answer, across the pop
OE_FRAME equ 72           ; + 3 pushes = 96
DEF_FUNC_LOCAL cg_one_except, OE_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - OE_END], rcx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - OE_LINE], rcx
    mov ecx, [rax + AstNode.b]
    mov [rbp - OE_NAME], rcx

    mov rdi, r12
    call cg_label_new
    mov [rbp - OE_NEXT], rax

    ; A bare `except:` matches anything and needs no test.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.a]
    test ecx, ecx
    jz .bind

    mov edx, ecx
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc
    mov rdi, r12
    mov esi, OP_CHECK_EXC_MATCH
    xor edx, edx
    mov rcx, [rbp - OE_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_POP_JUMP_IF_FALSE
    mov rdx, [rbp - OE_NEXT]
    mov rcx, [rbp - OE_LINE]
    call cg_emit_jump

.bind:
    cmp qword [rbp - OE_NAME], 0
    jne .bind_name
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - OE_LINE]
    call cg_emit
    jmp .body
.bind_name:
    mov eax, [r12 + CompUnit.curline]
    mov [rbp - OE_OLDL], rax
    mov eax, [rbp - OE_LINE]
    mov [r12 + CompUnit.curline], eax
    mov rsi, [rbp - OE_NAME]
    mov rdi, rbx
    call ast_obj_at
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    mov ecx, CTX_STORE
    xor r8d, r8d
    call cg_nameop
    mov rcx, [rbp - OE_OLDL]
    mov [r12 + CompUnit.curline], ecx
    test eax, eax
    jz .fail
    ; From here the name is bound, so an exception inside the clause has to
    ; unbind it before propagating.
    mov rdi, r12
    call cg_label_new
    mov [rbp - OE_DEL], rax
    mov rdi, r12
    mov rsi, rax
    mov edx, 1
    call cg_push_handler

.body:
    ; Registering the handler node itself, rather than a sentinel, is what
    ; lets cg_unwind_finallys find the bound name to unbind.
    mov rdi, r12
    mov rsi, r13
    call cg_finally_push
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_check_blocks
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_body
    mov [rbp - OE_RES], rax
    mov rdi, r12
    call cg_finally_pop
    mov rax, [rbp - OE_RES]
    test eax, eax
    jz .fail

    cmp qword [rbp - OE_NAME], 0
    je .plain_exit
    mov rdi, r12
    call cg_pop_handler
    mov rdi, r12
    mov esi, OP_POP_EXCEPT
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - OE_NAME]
    xor ecx, ecx
    call cg_clear_exc_name
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, [rbp - OE_END]
    xor ecx, ecx
    call cg_emit_jump

    ; The exceptional path out of the clause: unbind, then re-raise.
    mov rdi, r12
    mov rsi, [rbp - OE_DEL]
    call cg_label_bind
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - OE_NAME]
    xor ecx, ecx
    call cg_clear_exc_name
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_RERAISE
    mov edx, 1
    xor ecx, ecx
    call cg_emit
    jmp .next

.plain_exit:
    mov rdi, r12
    mov esi, OP_POP_EXCEPT
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, [rbp - OE_END]
    xor ecx, ecx
    call cg_emit_jump

.next:
    mov rdi, r12
    mov rsi, [rbp - OE_NEXT]
    call cg_label_bind
    mov eax, 1
    jmp .ret
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_one_except

;; ============================================================================
;; cg_clear_exc_name(Comp *c, CompUnit *u, uint32_t nameobj, int line)
;;   -> eax = 1 ok, 0 error
;; `e = None; del e`, which is what Python does at the end of an except clause.
;; ============================================================================
CE2_OLDL  equ 8
CE2_NAME  equ 24
CE2_LINE  equ 32
CE2_FRAME equ 40          ; + 3 pushes = 64
DEF_FUNC_LOCAL cg_clear_exc_name, CE2_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov [rbp - CE2_NAME], rdx
    mov [rbp - CE2_LINE], rcx

    LOAD_NONE rsi
    INCREF rsi
    mov rdi, r12
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - CE2_LINE]
    call cg_emit

    mov rsi, [rbp - CE2_NAME]
    mov rdi, rbx
    call ast_obj_at
    mov r13, rax
    mov eax, [r12 + CompUnit.curline]
    mov [rbp - CE2_OLDL], rax
    mov eax, [rbp - CE2_LINE]
    mov [r12 + CompUnit.curline], eax
    mov rdx, r13
    mov rdi, rbx
    mov rsi, r12
    mov ecx, CTX_STORE
    xor r8d, r8d
    call cg_nameop
    test eax, eax
    jz .fail_restore
    mov rdx, r13
    mov rdi, rbx
    mov rsi, r12
    mov ecx, CTX_DEL
    xor r8d, r8d
    call cg_nameop
    mov rcx, [rbp - CE2_OLDL]
    mov [r12 + CompUnit.curline], ecx
    jmp .ret
.fail_restore:
    mov rcx, [rbp - CE2_OLDL]
    mov [r12 + CompUnit.curline], ecx
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_clear_exc_name

;; ============================================================================
;; cg_s_with - `with a as x, b: body`
;;
;;     <manager>; BEFORE_WITH        -> pushes __exit__ and __enter__'s result
;;     [store the as-target | POP_TOP]
;;     <body>
;;     LOAD_CONST None x3; CALL 2; POP_TOP     -> __exit__(None, None, None)
;;   L_exc:
;;     PUSH_EXC_INFO; WITH_EXCEPT_START
;;     POP_JUMP_IF_TRUE L_suppress
;;     RERAISE 2
;;   L_suppress: POP_TOP; POP_EXCEPT; POP_TOP; POP_TOP
;;
;; The three Nones in the normal-path call are the arguments __exit__ takes;
;; the first occupies the self slot, which is why CALL's oparg is 2 for three
;; operands.  Multiple items nest, innermost last.
;; ============================================================================
CW_LINE  equ 32
CW_I     equ 40
CW_N     equ 48
CW_FRAME equ 88           ; + 3 pushes = 112
DEF_FUNC cg_s_with, CW_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CW_LINE], rcx
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CW_N], rcx
    cmp byte [rax + AstNode.subkind], 0
    je .allowed
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_async_ok
    test eax, eax
    jz .ret
.allowed:
    mov qword [rbp - CW_I], 0
    mov rdi, rbx
    mov rsi, r13
    xor edx, edx
    call cg_with_item
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_s_with

;; ============================================================================
;; cg_with_item(Comp *c, uint32_t with, uint64_t i) -> 1 ok, 0 error
;; One context manager, with the remaining ones (and finally the body) nested
;; inside it.  Recursion is the natural shape here: `with a, b:` is exactly
;; `with a: with b:`.
;; ============================================================================
WI_I     equ 24
WI_UNIT  equ 32
WI_LINE  equ 40
WI_ITEM  equ 48
WI_EXC   equ 56
WI_CLEAN equ 64
WI_SUPP  equ 72
WI_N     equ 80
WI_ASYNC equ 88
WI_TGT   equ 96           ; the `as` target, across the region open
WI_CTX   equ 104          ; context_expr node (single-line span for __exit__)
WI_TMP   equ 112          ; the pop loop's counter, across cg_emit
WI_FRAME equ 120          ; + 3 pushes = 144, 16-aligned
DEF_FUNC_LOCAL cg_with_item, WI_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r13, rsi
    mov [rbp - WI_I], rdx
    mov r12, [rbx + Comp.cur_unit]
    mov [rbp - WI_UNIT], r12

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - WI_LINE], rcx
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - WI_N], rcx
    movzx ecx, byte [rax + AstNode.subkind]
    mov [rbp - WI_ASYNC], rcx

    mov rax, [rbp - WI_I]
    cmp rax, [rbp - WI_N]
    jb .one_item
    ; Past the last manager: emit the body.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_block
    jmp .ret

.one_item:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - WI_I]
    mov rdi, rbx
    call ast_child
    mov [rbp - WI_ITEM], rax

    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov edx, [rax + AstNode.a]          ; the manager expression
    mov [rbp - WI_CTX], rdx
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - WI_CTX]
    call cg_set_loc
    mov ecx, [r12 + CompUnit.curline]
    mov [rbp - WI_LINE], rcx

    ; `async with` differs only in the two awaits it threads through: one on
    ; what __aenter__ returns, one on what each __aexit__ returns.  The block
    ; structure, the suppression test and the cleanup region are identical.
    cmp qword [rbp - WI_ASYNC], 0
    jne .async_enter
    mov rdi, r12
    mov esi, OP_BEFORE_WITH
    xor edx, edx
    mov rcx, [rbp - WI_LINE]
    call cg_emit
    jmp .entered
.async_enter:
    mov rdi, r12
    mov esi, OP_BEFORE_ASYNC_WITH
    xor edx, edx
    mov rcx, [rbp - WI_LINE]
    call cg_emit
    mov rdi, r12
    mov rsi, [rbp - WI_LINE]
    mov edx, 1
    call cg_await_value
    test eax, eax
    jz .fail
.entered:

    mov rdi, r12
    call cg_label_new
    mov [rbp - WI_EXC], rax

    ; Bind or discard __enter__'s result BEFORE opening the protected region.
    ; The region's depth is taken from its first instruction, and only once the
    ; enter-result is gone is the stack at the level the handler restores to --
    ; just the bound __exit__.  CPython covers this instruction too and derives
    ; the depth differently; the cost here is that an exception raised by an
    ; exotic `as` target (a subscript store, say) would not run __exit__.
    mov rdi, rbx
    mov rsi, [rbp - WI_ITEM]
    call ast_at
    mov ecx, [rax + AstNode.b]
    mov [rbp - WI_TGT], rcx

    ; The region opens immediately after BEFORE_WITH, before the `as` target
    ; is stored -- CPython's range starts there too.  Emitting the store
    ; outside it meant a failing unpack skipped __exit__ entirely.
    mov rdi, r12
    mov rsi, [rbp - WI_EXC]
    mov edx, 1                          ; lasti
    call cg_push_handler
    ; The enter-result is still on the stack where the region opens, and the
    ; handler unwinds it away before PUSH_EXC_INFO.
    mov eax, [r12 + CompUnit.cur_handler]
    mov rdx, [r12 + CompUnit.handlers + Buf.data]
    imul rax, rax, Handler_size
    mov dword [rdx + rax + Handler.bias], 1
    mov esi, CG_WITH_TAG
    cmp qword [rbp - WI_ASYNC], 0
    je .mark_sync
    mov esi, CG_AWITH_TAG
.mark_sync:
    or esi, [rbp - WI_CTX]              ; context_expr node for __exit__ span
    mov rdi, r12
    call cg_finally_push
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - WI_CTX]
    call cg_check_blocks
    test eax, eax
    jz .fail

    mov rcx, [rbp - WI_TGT]
    test ecx, ecx
    jz .discard
    mov rdx, rcx
    mov rdi, rbx
    mov rsi, r12
    call cg_store
    test eax, eax
    jz .fail
    jmp .body
.discard:
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - WI_LINE]
    call cg_emit

.body:
    mov rdi, rbx
    mov rsi, r13
    mov rdx, [rbp - WI_I]
    inc rdx
    call cg_with_item
    test eax, eax
    jz .fail

    mov rdi, r12
    call cg_finally_pop
    mov rdi, r12
    call cg_pop_handler

    ; The normal exit: __exit__(None, None, None), result discarded.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - WI_CTX]
    call cg_set_loc
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - WI_LINE]
    mov rcx, [rbp - WI_ASYNC]
    call cg_call_exit_none
    test eax, eax
    jz .fail
    mov rdi, r12
    call cg_label_new
    mov [rbp - WI_SUPP], rax
    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, rax
    mov rcx, [rbp - WI_LINE]
    call cg_emit_jump

    ; The exceptional exit.
    mov rdi, r12
    mov rsi, [rbp - WI_EXC]
    call cg_label_bind
    ; The cleanup region has to START at PUSH_EXC_INFO, not after it: the depth
    ; the unwinder truncates to is the minimum over the region, and only this
    ; instruction sits at the depth the handler expects to find beneath the
    ; exception.
    mov rdi, r12
    call cg_label_new
    mov [rbp - WI_CLEAN], rax
    mov rdi, r12
    mov rsi, rax
    mov edx, 1
    call cg_push_handler
    mov rdi, r12
    mov esi, OP_PUSH_EXC_INFO
    xor edx, edx
    mov rcx, [rbp - WI_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_WITH_EXCEPT_START
    xor edx, edx
    mov rcx, [rbp - WI_LINE]
    call cg_emit
    cmp qword [rbp - WI_ASYNC], 0
    je .tested
    mov rdi, r12
    mov rsi, [rbp - WI_LINE]
    mov edx, 2
    call cg_await_value
    test eax, eax
    jz .fail
.tested:

    mov rdi, r12
    call cg_label_new
    mov [rbp - WI_ITEM], rax            ; the suppression path
    mov rdi, r12
    mov esi, OP_POP_JUMP_IF_TRUE
    mov rdx, rax
    mov rcx, [rbp - WI_LINE]
    call cg_emit_jump
    mov rdi, r12
    mov esi, OP_RERAISE
    mov edx, 2
    mov rcx, [rbp - WI_LINE]
    call cg_emit

    mov rdi, r12
    mov rsi, [rbp - WI_ITEM]
    call cg_label_bind
    mov rdi, r12
    call cg_pop_handler
    ; __exit__ returned true: drop its result, the exception state and the two
    ; values BEFORE_WITH left behind.
    mov ecx, 4
.pop_loop:
    mov [rbp - WI_TMP], rcx
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - WI_LINE]
    cmp qword [rbp - WI_TMP], 3
    jne .plain_pop
    mov esi, OP_POP_EXCEPT
.plain_pop:
    call cg_emit
    mov rcx, [rbp - WI_TMP]
    dec ecx
    jnz .pop_loop

    ; The exception was suppressed, so carry on after the with.  Without this
    ; jump control falls straight into the cleanup block below, which exists
    ; only to be reached through the exception table.
    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, [rbp - WI_SUPP]
    mov rcx, [rbp - WI_LINE]
    call cg_emit_jump

    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - WI_CLEAN]
    mov rcx, [rbp - WI_LINE]
    call cg_exc_cleanup

    mov rdi, r12
    mov rsi, [rbp - WI_SUPP]
    call cg_label_bind
    mov eax, 1
    jmp .ret
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_with_item

;; ============================================================================
;; cg_call_exit_none(Comp *c, CompUnit *u, int line, int is_async)
;;   -> eax = 1 ok, 0 error
;; __exit__(None, None, None) on the normal path.  CALL's oparg is 2 because
;; the first None sits in the slot a bound method's self would occupy.  An
;; async manager's __aexit__ returns an awaitable, so the result is driven to
;; completion before it is discarded.
;; ============================================================================
CX_LINE  equ 16
CX_I     equ 24
CX_ASYNC equ 32
CX_FRAME equ 48           ; + 2 pushes = 64
DEF_FUNC_LOCAL cg_call_exit_none, CX_FRAME
    push rbx
    push r12
    mov rbx, rsi
    mov [rbp - CX_LINE], rdx
    mov [rbp - CX_ASYNC], rcx
    mov qword [rbp - CX_I], 3
.loop:
    LOAD_NONE rsi
    INCREF rsi
    mov rdi, rbx
    call cg_const
    mov rdx, rax
    mov rdi, rbx
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - CX_LINE]
    call cg_emit
    dec qword [rbp - CX_I]
    jnz .loop
    mov rdi, rbx
    mov esi, OP_CALL
    mov edx, 2
    mov rcx, [rbp - CX_LINE]
    call cg_emit
    cmp qword [rbp - CX_ASYNC], 0
    je .discard
    mov rdi, rbx
    mov rsi, [rbp - CX_LINE]
    mov edx, 2
    call cg_await_value
    test eax, eax
    jz .ret
.discard:
    mov rdi, rbx
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - CX_LINE]
    call cg_emit
    mov eax, 1
.ret:
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_call_exit_none

;; ============================================================================
;; (was compiler/codegen_egroup.asm)
;; ============================================================================

section .text



; --- cg_except_star_clauses ---
ES_END   equ 32
ES_LINE  equ 40
ES_H     equ 48
ES_I     equ 56
ES_N     equ 64
ES_CLEAN equ 72
ES_RERA  equ 80
ES_FRAME equ 88           ; + 3 pushes = 112

section .text

;; ============================================================================
;; cg_except_star_clauses(Comp *c, CompUnit *u, uint32_t try, uint64_t end)
;;   -> 1 ok, 0 error
;; ============================================================================
DEF_FUNC_LOCAL cg_except_star_clauses, ES_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - ES_END], rcx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - ES_LINE], rcx
    mov ecx, [rax + AstNode.a]          ; the block of clauses
    mov [rbp - ES_H], rcx
    test ecx, ecx
    jz .ok

    mov rdi, r12
    call cg_label_new
    mov [rbp - ES_CLEAN], rax
    mov rdi, r12
    mov rsi, rax
    mov edx, 1                          ; lasti
    call cg_push_handler

    mov rdi, r12
    mov esi, OP_PUSH_EXC_INFO
    xor edx, edx
    xor ecx, ecx                        ; synthetic except* plumbing: NO_LINE
    call cg_emit
    mov rdi, r12
    mov esi, OP_BUILD_LIST
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    ; The group itself stays beneath everything, because PREP_RERAISE_STAR
    ; needs it at the end to rebuild what is left.
    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 2
    xor ecx, ecx
    call cg_emit

    mov rdi, rbx
    mov rsi, [rbp - ES_H]
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - ES_N], rcx
    mov qword [rbp - ES_I], 0
.clause_loop:
    mov rax, [rbp - ES_I]
    cmp rax, [rbp - ES_N]
    jae .finish
    mov rdi, rbx
    mov rsi, [rbp - ES_H]
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - ES_I]
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rax
    call cg_one_star_except
    test eax, eax
    jz .fail
    inc qword [rbp - ES_I]
    jmp .clause_loop

.finish:
    ; Whatever no clause claimed joins the list of what the bodies raised, and
    ; the intrinsic decides between the two ways out.
    mov rdi, r12
    mov esi, OP_LIST_APPEND
    mov edx, 1
    xor ecx, ecx                        ; synthetic except* finish: NO_LINE
    call cg_emit
    mov rdi, r12
    mov esi, OP_CALL_INTRINSIC_2
    mov edx, INTRINSIC_PREP_RERAISE_STAR
    xor ecx, ecx
    call cg_emit
    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 1
    xor ecx, ecx
    call cg_emit
    mov rdi, r12
    call cg_label_new
    mov [rbp - ES_RERA], rax
    mov rdi, r12
    mov esi, OP_POP_JUMP_IF_NOT_NONE
    mov rdx, rax
    xor ecx, ecx
    call cg_emit_jump

    ; Nothing left: drop the None and restore the previous exception state.
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    xor ecx, ecx
    call cg_emit

    ; The protected region ends here, before either exit's POP_EXCEPT.  Leaving
    ; it open over them means the RERAISE below is caught by its own cleanup
    ; block, which pops an exception state that is already gone.
    mov rdi, r12
    call cg_pop_handler

    mov rdi, r12
    mov esi, OP_POP_EXCEPT
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, [rbp - ES_END]
    xor ecx, ecx
    call cg_emit_jump

    ; Something is left: it goes out in place of the original group.
    mov rdi, r12
    mov rsi, [rbp - ES_RERA]
    call cg_label_bind
    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 2
    xor ecx, ecx
    call cg_emit
    mov rdi, r12
    mov esi, OP_POP_EXCEPT
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    mov rdi, r12
    mov esi, OP_RERAISE
    xor edx, edx
    xor ecx, ecx
    call cg_emit

    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - ES_CLEAN]
    xor ecx, ecx
    call cg_exc_cleanup
.ok:
    mov eax, 1
    jmp .ret
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_except_star_clauses

;; ============================================================================
;; cg_one_star_except(Comp *c, CompUnit *u, uint32_t handler) -> 1 ok, 0 error
;; One `except*` clause.  Entered with the unmatched remainder on top; leaves
;; the new remainder there, matched or not.
;; ============================================================================
OS_OLDL  equ 8
OS_LINE  equ 40
OS_NAME  equ 48
OS_NEXT  equ 56
OS_AFTER equ 64
OS_RAISE equ 72
OS_RES   equ 80           ; cg_body's answer, across the pop
OS_FRAME equ 88           ; + 3 pushes = 112
DEF_FUNC_LOCAL cg_one_star_except, OS_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - OS_LINE], rcx
    mov ecx, [rax + AstNode.b]
    mov [rbp - OS_NAME], rcx
    mov ecx, [rax + AstNode.a]          ; the type -- required for except*
    test ecx, ecx
    jz .bare

    mov edx, ecx
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc
    mov rdi, r12
    mov esi, OP_CHECK_EG_MATCH
    xor edx, edx
    mov rcx, [rbp - OS_LINE]
    call cg_emit

    mov rdi, r12
    call cg_label_new
    mov [rbp - OS_NEXT], rax
    mov rdi, r12
    call cg_label_new
    mov [rbp - OS_AFTER], rax

    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 1
    mov rcx, [rbp - OS_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_POP_JUMP_IF_NONE
    mov rdx, [rbp - OS_NEXT]
    mov rcx, [rbp - OS_LINE]
    call cg_emit_jump

    ; Bind the subgroup, or drop it.
    cmp qword [rbp - OS_NAME], 0
    je .discard
    mov eax, [r12 + CompUnit.curline]
    mov [rbp - OS_OLDL], rax
    mov eax, [rbp - OS_LINE]
    mov [r12 + CompUnit.curline], eax
    mov rsi, [rbp - OS_NAME]
    mov rdi, rbx
    call ast_obj_at
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    mov ecx, CTX_STORE
    xor r8d, r8d
    call cg_nameop
    mov rcx, [rbp - OS_OLDL]
    mov [r12 + CompUnit.curline], ecx
    test eax, eax
    jz .fail
    jmp .body
.discard:
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - OS_LINE]
    call cg_emit

.body:
    ; A body that raises does not stop the chain: what it raised joins the
    ; list, and the next clause still sees the remainder.  The region opens
    ; here, with the remainder on top, which is the depth it unwinds to.
    mov rdi, r12
    call cg_label_new
    mov [rbp - OS_RAISE], rax
    mov rdi, r12
    mov rsi, rax
    mov edx, 1                          ; lasti
    call cg_push_handler

    mov rdi, r12
    mov esi, CG_ESTAR_MARK
    call cg_finally_push
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_check_blocks
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_body
    mov [rbp - OS_RES], rax
    mov rdi, r12
    call cg_finally_pop
    mov rax, [rbp - OS_RES]
    test eax, eax
    jz .fail
    mov rdi, r12
    call cg_pop_handler

    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - OS_NAME]
    xor ecx, ecx                        ; synthetic except* cleanup: NO_LINE
    call cg_clear_star_name
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, [rbp - OS_AFTER]
    xor ecx, ecx
    call cg_emit_jump

    mov rdi, r12
    mov rsi, [rbp - OS_RAISE]
    call cg_label_bind
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - OS_NAME]
    xor ecx, ecx
    call cg_clear_star_name
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_LIST_APPEND
    mov edx, 3
    xor ecx, ecx
    call cg_emit
    mov rdi, r12
    mov esi, OP_POP_TOP                 ; the offset the unwinder pushed
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, [rbp - OS_AFTER]
    xor ecx, ecx
    call cg_emit_jump

    ; No match: drop the None CHECK_EG_MATCH left.
    mov rdi, r12
    mov rsi, [rbp - OS_NEXT]
    call cg_label_bind
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    xor ecx, ecx
    call cg_emit

    mov rdi, r12
    mov rsi, [rbp - OS_AFTER]
    call cg_label_bind
    mov eax, 1
    jmp .ret

.bare:
    mov rdi, rbx
    CSTRING rsi, "except* must name an exception type"
    call cg_error
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_one_star_except

;; ============================================================================
;; cg_clear_star_name(Comp *c, CompUnit *u, uint32_t nameobj, int line)
;;   -> eax = 1 ok, 0 error
;; The name unbinding, skipped when the clause did not bind one.
;; ============================================================================
DEF_FUNC_BARE_LOCAL cg_clear_star_name
    test edx, edx
    jnz cg_clear_exc_name
    mov eax, 1
    ret
END_FUNC cg_clear_star_name

;; ============================================================================
;; (was compiler/codegen_async.asm)
;; ============================================================================

section .text

extern cg_emit_jump_back
extern cg_loop_pop
extern cg_check_blocks
extern cg_loop_push

global cg_send_loop
global cg_e_await
global cg_s_asyncfor
global cg_await_value

section .text

;; ============================================================================
;; cg_send_loop(CompUnit *u, uint64_t line, uint64_t resume_arg) -> 1 ok, 0 err
;;
;; Stack in:  ... receiver, sent_value       (the value is normally None)
;; Stack out: ... result
;;
;;   top:   SEND end
;;          [handler -> throw, covering the YIELD_VALUE only]
;;          YIELD_VALUE
;;          RESUME resume_arg
;;          JUMP_BACKWARD_NO_INTERRUPT top
;;   throw: CLEANUP_THROW
;;   end:   END_SEND
;;
;; CPython puts the CLEANUP_THROW out of line and jumps back to `end`; putting
;; it immediately above `end` and letting it fall through is the same code with
;; the jump removed.  Nothing reaches it by fallthrough, because
;; JUMP_BACKWARD_NO_INTERRUPT does not fall through.
;; ============================================================================
SL_LINE   equ 16
SL_RESUME equ 24
SL_TOP    equ 32
SL_END    equ 40
SL_THROW  equ 48
SL_FRAME  equ 56          ; + 1 push = 64
DEF_FUNC cg_send_loop, SL_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - SL_LINE], rsi
    mov [rbp - SL_RESUME], rdx

    mov rdi, rbx
    call cg_label_new
    mov [rbp - SL_TOP], rax
    mov rdi, rbx
    call cg_label_new
    mov [rbp - SL_END], rax
    mov rdi, rbx
    call cg_label_new
    mov [rbp - SL_THROW], rax

    mov rdi, rbx
    mov rsi, [rbp - SL_TOP]
    call cg_label_bind
    mov rdi, rbx
    mov esi, OP_SEND
    mov rdx, [rbp - SL_END]
    mov rcx, [rbp - SL_LINE]
    call cg_emit_jump

    ; The region opens here, with the receiver and the sent value on the stack;
    ; that is the depth CLEANUP_THROW expects to find beneath the exception.
    mov rdi, rbx
    mov rsi, [rbp - SL_THROW]
    xor edx, edx                        ; no lasti
    call cg_push_handler
    mov rdi, rbx
    mov esi, OP_YIELD_VALUE
    xor edx, edx
    mov rcx, [rbp - SL_LINE]
    call cg_emit
    mov rdi, rbx
    call cg_pop_handler

    mov rdi, rbx
    mov esi, OP_RESUME
    mov rdx, [rbp - SL_RESUME]
    mov rcx, [rbp - SL_LINE]
    call cg_emit
    mov rdi, rbx
    mov esi, OP_JUMP_BACKWARD_NO_INTERRUPT
    mov rdx, [rbp - SL_TOP]
    mov rcx, [rbp - SL_LINE]
    call cg_emit_jump_back

    mov rdi, rbx
    mov rsi, [rbp - SL_THROW]
    call cg_label_bind
    mov rdi, rbx
    mov esi, OP_CLEANUP_THROW
    xor edx, edx
    mov rcx, [rbp - SL_LINE]
    call cg_emit

    mov rdi, rbx
    mov rsi, [rbp - SL_END]
    call cg_label_bind
    mov rdi, rbx
    mov esi, OP_END_SEND
    xor edx, edx
    mov rcx, [rbp - SL_LINE]
    call cg_emit
    mov eax, 1
    pop rbx
    leave
    ret
END_FUNC cg_send_loop

;; ============================================================================
;; cg_await_value(CompUnit *u, uint64_t line, uint64_t which) -> 1 ok, 0 err
;; Await whatever is on top of the stack.  `which` is GET_AWAITABLE's oparg,
;; which only affects the message in the TypeError it raises: 0 for a plain
;; `await`, 1 for __aenter__, 2 for __aexit__.
;; ============================================================================
AV_LINE  equ 16
AV_FRAME equ 24           ; + 1 push = 32
DEF_FUNC cg_await_value, AV_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - AV_LINE], rsi

    mov rdi, rbx
    mov esi, OP_GET_AWAITABLE
    ; rdx already holds `which`
    mov rcx, [rbp - AV_LINE]
    call cg_emit

    LOAD_NONE rsi
    INCREF rsi
    mov rdi, rbx
    call cg_const
    mov rdx, rax
    mov rdi, rbx
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - AV_LINE]
    call cg_emit

    mov rdi, rbx
    mov rsi, [rbp - AV_LINE]
    mov edx, 3
    call cg_send_loop
    pop rbx
    leave
    ret
END_FUNC cg_await_value

;; ============================================================================
;; cg_async_ok(rdi = Comp*, rsi = CompUnit*, edx = the node of an await, an
;;   `async for` or an `async with`) -> eax = 1, or 0 with a SyntaxError
;;   recorded when what is being compiled is not asynchronous
;; ============================================================================
AO_COMP  equ 8
AO_NODE  equ 16
AO_FRAME equ 16           ; + 0 pushes = 16
DEF_FUNC_LOCAL cg_async_ok, AO_FRAME
    mov [rbp - AO_COMP], rdi
    mov [rbp - AO_NODE], rdx
    mov esi, [rsi + CompUnit.scope]
    call sym_at
    mov ecx, [rax + Scope.kind]
    mov edx, [rax + Scope.flags]
    mov rdi, [rbp - AO_COMP]
    cmp ecx, SCOPE_COMP
    je .fine
    cmp ecx, SCOPE_FUNCTION
    je .function
    cmp ecx, SCOPE_MODULE
    jne .refuse
    cmp dword [rdi + Comp.allow_top_level_await], 0
    je .refuse
.fine:
    mov eax, 1
    leave
    ret
.function:
    test edx, SCF_ASYNC_DEF
    jnz .fine
.refuse:
    push rcx
    push rcx                            ; 16-byte aligned
    mov rsi, [rbp - AO_NODE]
    call ast_at
    pop rcx
    pop rcx
    movzx eax, byte [rax + AstNode.kind]
    CSTRING rdx, "'async for' outside async function"
    cmp eax, AST_FOR
    je .say
    CSTRING rdx, "'async with' outside async function"
    cmp eax, AST_AWAIT
    jne .say
    CSTRING rdx, "'await' outside async function"
    cmp ecx, SCOPE_FUNCTION
    je .say
    cmp ecx, SCOPE_LAMBDA
    je .say
    CSTRING rdx, "'await' outside function"
.say:
    mov rdi, [rbp - AO_COMP]
    mov rsi, [rbp - AO_NODE]
    call comp_error_node
    xor eax, eax
    leave
    ret
END_FUNC cg_async_ok

;; ============================================================================
;; cg_e_await(Comp *c, CompUnit *u, uint32_t node) -> 1 ok, 0 error
;; ============================================================================
EA_LINE  equ 24
EA_FRAME equ 40           ; + 3 pushes = 64
DEF_FUNC cg_e_await, EA_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call cg_async_ok
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - EA_LINE], rcx
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail

    mov rdi, r12
    mov rsi, [rbp - EA_LINE]
    xor edx, edx
    call cg_await_value
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_await

;; ============================================================================
;; cg_s_asyncfor(Comp *c, CompUnit *u, uint32_t node) -> 1 ok, 0 error
;;
;;         <iter>; GET_AITER
;;   top:  [handler -> exc, depth = just the iterator]
;;         GET_ANEXT; LOAD_CONST None; <send loop>
;;         [pop]
;;         <store target>; <body>; JUMP_BACKWARD top
;;   exc:  END_ASYNC_FOR
;;         <else>
;;   end:
;;
;; The protected region is what makes the loop terminate: __anext__ raises
;; StopAsyncIteration rather than returning a sentinel, so the exit edge is an
;; exception edge.  END_ASYNC_FOR swallows exactly that exception, drops the
;; iterator with it, and re-raises anything else.  The region deliberately ends
;; before the target store, so an exception from the body is the caller's.
;; ============================================================================
AF_LINE  equ 32
AF_TOP   equ 40
AF_EXC   equ 48
AF_END   equ 56
AF_RES   equ 64           ; cg_block's answer, across the pop
AF_FRAME equ 72           ; + 3 pushes = 96
DEF_FUNC cg_s_asyncfor, AF_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call cg_async_ok
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - AF_LINE], rcx

    mov edx, [rax + AstNode.b]          ; the iterable
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_GET_AITER
    xor edx, edx
    mov rcx, [rbp - AF_LINE]
    call cg_emit

    mov rdi, r12
    call cg_label_new
    mov [rbp - AF_TOP], rax
    mov rdi, r12
    call cg_label_new
    mov [rbp - AF_EXC], rax
    mov rdi, r12
    call cg_label_new
    mov [rbp - AF_END], rax

    mov rdi, r12
    mov rsi, [rbp - AF_TOP]
    call cg_label_bind
    mov rdi, r12
    mov rsi, [rbp - AF_EXC]
    xor edx, edx                        ; no lasti
    call cg_push_handler

    mov rdi, r12
    mov esi, OP_GET_ANEXT
    xor edx, edx
    mov rcx, [rbp - AF_LINE]
    call cg_emit
    LOAD_NONE rsi
    INCREF rsi
    mov rdi, r12
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - AF_LINE]
    call cg_emit
    mov rdi, r12
    mov rsi, [rbp - AF_LINE]
    mov edx, 3
    call cg_send_loop
    test eax, eax
    jz .fail
    mov rdi, r12
    call cg_pop_handler

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]          ; the loop target
    mov rdi, rbx
    mov rsi, r12
    call cg_store
    test eax, eax
    jz .fail

    mov rdi, r12
    mov rsi, [rbp - AF_END]             ; break
    mov rdx, [rbp - AF_TOP]             ; continue
    mov ecx, 1                          ; break must drop the iterator
    call cg_loop_push
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_check_blocks
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.c]          ; the body
    mov rdi, rbx
    mov rsi, r12
    call cg_block
    mov [rbp - AF_RES], rax
    mov rdi, r12
    call cg_loop_pop
    mov rax, [rbp - AF_RES]
    test eax, eax
    jz .fail

    mov rdi, r12
    mov esi, OP_JUMP_BACKWARD
    mov rdx, [rbp - AF_TOP]
    xor ecx, ecx                        ; synthetic async-for back-edge: NO_LINE
    call cg_emit_jump_back

    mov rdi, r12
    mov rsi, [rbp - AF_EXC]
    call cg_label_bind
    ; At the iterable: it ends the `for`, not the body.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.b]
    mov rdi, rbx
    mov rsi, r12
    call cg_set_loc
    mov rdi, r12
    mov esi, OP_END_ASYNC_FOR
    xor edx, edx
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.clist]      ; the else block
    mov rdi, rbx
    mov rsi, r12
    call cg_block
    test eax, eax
    jz .fail

    mov rdi, r12
    mov rsi, [rbp - AF_END]
    call cg_label_bind
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_s_asyncfor

