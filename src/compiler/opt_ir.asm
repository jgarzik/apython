; opt_ir.asm - Instruction-level peephole, jump-threading, and DCE pass
;
; Runs on CompUnit.instrs inside asm_assemble() right after asm_check_labels()
; and right before asm_resolve().  Operates on the flat 32-byte Instr[] stream
; with symbolic label IDs, keeping CompUnit.labels and CompUnit.handlers in
; sync across every rewrite and compaction.
;
; Passes (iterated to a small fixpoint):
;   1. Local peepholes:
;      - UNARY_NOT + POP_JUMP_IF_{FALSE,TRUE} -> flipped POP_JUMP_IF_{TRUE,FALSE}
;      - LOAD_CONST k + RETURN_VALUE          -> RETURN_CONST k
;      - LOAD_CONST k + POP_JUMP_IF_*         -> NOP pair or JUMP_FORWARD
;      - LOAD_CONST k + COPY 1 + POP_JUMP_IF_{FALSE,TRUE} [+ POP_TOP]
;      - BUILD_TUPLE n + UNPACK_SEQUENCE n (n=1..3) -> NOP / SWAP 2 / SWAP 3
;      - SWAP n + n*(STORE_FAST|POP_TOP) (distinct locals) -> permuted stores
;   2. Jump threading & jump-to-return inlining:
;      - Unconditional jump to RETURN_VALUE / RETURN_CONST -> inline return
;      - JUMP_FORWARD to next non-NOP -> NOP
;      - Jump to unconditional jump -> retarget directly (inverting forward-only
;        POP_JUMP_IF_* + inserting JUMP_BACKWARD when final target is backward)
;   3. Reachability dead-code elimination + NOP compaction with full remapping
;      of CompUnit.labels and CompUnit.handlers[].open.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"
%include "compiler.inc"

extern ap_malloc
extern ap_free
extern buf_reserve
extern cg_label_new
extern opt_const_truthy
extern op_meta

section .text

;; ============================================================================
;; opt_next_real(rdi = Instr *arr, rsi = uint64_t n, rdx = uint64_t idx)
;;   -> rax = first index >= idx that is not a removable (no-line) OP_NOP, or n
;; ============================================================================
DEF_FUNC_BARE_LOCAL opt_next_real
    mov rax, rdx
.loop:
    cmp rax, rsi
    jae .done
    mov rcx, rax
    shl rcx, INSTR_SHIFT
    cmp byte [rdi + rcx + Instr.opcode], OP_NOP
    jne .done
    cmp dword [rdi + rcx + Instr.line], 0
    je .skip
    test byte [rdi + rcx + Instr.flags], IF_NOLINE
    jz .done
.skip:
    inc rax
    jmp .loop
.done:
    ret
END_FUNC opt_next_real

;; ============================================================================
;; opt_is_uncond_jump(edi = opcode) -> eax = 1 if JUMP_FORWARD / JUMP_BACKWARD
;;   / JUMP_BACKWARD_NO_INTERRUPT, else 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL opt_is_uncond_jump
    cmp edi, OP_JUMP_FORWARD
    je .yes
    cmp edi, OP_JUMP_BACKWARD
    je .yes
    cmp edi, OP_JUMP_BACKWARD_NO_INTERRUPT
    je .yes
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret
END_FUNC opt_is_uncond_jump

;; ============================================================================
;; opt_is_pop_jump(edi = opcode) -> eax = 1 if POP_JUMP_IF_{FALSE,TRUE,NONE,NOT_NONE}
;; ============================================================================
DEF_FUNC_BARE_LOCAL opt_is_pop_jump
    cmp edi, OP_POP_JUMP_IF_FALSE
    je .yes
    cmp edi, OP_POP_JUMP_IF_TRUE
    je .yes
    cmp edi, OP_POP_JUMP_IF_NONE
    je .yes
    cmp edi, OP_POP_JUMP_IF_NOT_NONE
    je .yes
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret
END_FUNC opt_is_pop_jump

;; ============================================================================
;; opt_make_nop(rdi = Instr *ins) -> nothing
;; Turn an instruction into a removable no-line NOP (preserving handler stamp).
;; Explicit source-level NOPs (from `pass` or `try:`) carry a real line number
;; without IF_NOLINE and are preserved so sys.settrace keeps their line events.
;; ============================================================================
DEF_FUNC_BARE_LOCAL opt_make_nop
    mov byte [rdi + Instr.opcode], OP_NOP
    mov byte [rdi + Instr.flags], IF_NOLINE
    mov dword [rdi + Instr.oparg], 0
    mov dword [rdi + Instr.line], 0
    ret
END_FUNC opt_make_nop

;; ============================================================================
;; opt_make_line_nop(rdi = Instr *ins) -> nothing
;; Turn an instruction into an OP_NOP while preserving its source line/col
;; metadata and handler stamp, so sys.settrace keeps its line event unless a
;; neighbouring instruction on the same line makes the NOP redundant.
;; ============================================================================
DEF_FUNC_BARE_LOCAL opt_make_line_nop
    mov byte [rdi + Instr.opcode], OP_NOP
    and byte [rdi + Instr.flags], ~(IF_LABELARG | IF_JREL_FWD | IF_JREL_BACK | IF_NOFALL)
    mov dword [rdi + Instr.oparg], 0
    ret
END_FUNC opt_make_line_nop

;; ============================================================================
;; opt_insert_jump_back(rdi = CompUnit *u, rsi = uint64_t pos, edx = uint32_t target_label)
;;   -> nothing
;;
;; Inserts `OP_JUMP_BACKWARD target_label` at `pos` (right after `pos - 1`),
;; shifting instrs[pos..N-1] right by 1, updating all bound labels >= pos and
;; all Handler.open >= pos, then flips instr[pos - 1]'s POP_JUMP_IF_* opcode
;; to jump forward over the inserted instruction to `pos + 1`.
;; ============================================================================
OIJ_POS   equ 24
OIJ_LBL   equ 32
OIJ_N     equ 40
OIJ_FRAME equ 48                        ; + 2 pushes = 64
DEF_FUNC_LOCAL opt_insert_jump_back, OIJ_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - OIJ_POS], rsi
    mov [rbp - OIJ_LBL], rdx
    mov r12, [rbx + CompUnit.instrs + Buf.len]
    mov [rbp - OIJ_N], r12

    ; Grow instrs by 1 slot (buf_reserve takes delta n and advances Buf.len).
    lea rdi, [rbx + CompUnit.instrs]
    mov esi, 1
    call buf_reserve

    ; Shift instrs[pos..N-1] -> instrs[pos+1..N] backwards by 32 bytes.
    mov rdx, [rbx + CompUnit.instrs + Buf.data]
    mov rcx, [rbp - OIJ_N]
    mov r8, [rbp - OIJ_POS]
.shift:
    cmp rcx, r8
    jbe .shift_done
    dec rcx
    mov r9, rcx
    shl r9, INSTR_SHIFT
    lea rsi, [rdx + r9]
    lea rdi, [rdx + r9 + Instr_size]
    mov rax, [rsi]
    mov [rdi], rax
    mov rax, [rsi + 8]
    mov [rdi + 8], rax
    mov rax, [rsi + 16]
    mov [rdi + 16], rax
    mov rax, [rsi + 24]
    mov [rdi + 24], rax
    jmp .shift
.shift_done:

    ; Populate inserted JUMP_BACKWARD at pos, copying metadata from pos - 1.
    mov r8, [rbp - OIJ_POS]
    mov r9, r8
    dec r9
    shl r9, INSTR_SHIFT
    lea rsi, [rdx + r9]                 ; prev = instr[pos - 1]
    lea rdi, [rsi + Instr_size]         ; cur  = instr[pos]
    mov byte [rdi + Instr.opcode], OP_JUMP_BACKWARD
    mov byte [rdi + Instr.flags], IF_LABELARG | IF_JREL_BACK | IF_NOFALL
    mov ax, [rsi + Instr.handler]
    mov [rdi + Instr.handler], ax
    mov eax, [rbp - OIJ_LBL]
    mov [rdi + Instr.oparg], eax
    mov eax, [rsi + Instr.line]
    mov [rdi + Instr.line], eax
    mov dword [rdi + Instr.offset], 0
    mov eax, [rsi + Instr.end_line]
    mov [rdi + Instr.end_line], eax
    mov eax, [rsi + Instr.col]
    mov [rdi + Instr.col], eax
    mov eax, [rsi + Instr.end_col]
    mov [rdi + Instr.end_col], eax
    mov dword [rdi + Instr.pad], 0

    ; Shift all bound labels with idx >= pos up by 1.
    mov rdx, [rbx + CompUnit.labels + Buf.data]
    mov rcx, [rbx + CompUnit.labels + Buf.len]
    mov r8d, [rbp - OIJ_POS]
    xor eax, eax
.fix_lbl:
    cmp rax, rcx
    jae .fix_lbl_done
    mov r9d, [rdx + rax*4]
    cmp r9d, r8d
    jl .lbl_next
    inc r9d
    mov [rdx + rax*4], r9d
.lbl_next:
    inc rax
    jmp .fix_lbl
.fix_lbl_done:

    ; Shift all Handler.open >= pos up by 1.
    mov rdx, [rbx + CompUnit.handlers + Buf.data]
    mov rcx, [rbx + CompUnit.handlers + Buf.len]
    mov r8d, [rbp - OIJ_POS]
    xor eax, eax
.fix_h:
    cmp rax, rcx
    jae .fix_h_done
    imul r9, rax, Handler_size
    mov r10d, [rdx + r9 + Handler.open]
    cmp r10d, r8d
    jl .h_next
    inc r10d
    mov [rdx + r9 + Handler.open], r10d
.h_next:
    inc rax
    jmp .fix_h
.fix_h_done:

    ; Allocate a fresh label bound at pos + 1, invert instr[pos - 1], and aim
    ; it at the fresh label.
    mov rdi, rbx
    call cg_label_new                   ; rax = new label id
    mov rdx, [rbx + CompUnit.labels + Buf.data]
    mov r8d, [rbp - OIJ_POS]
    inc r8d
    mov [rdx + rax*4], r8d

    mov rdx, [rbx + CompUnit.instrs + Buf.data]
    mov r9, [rbp - OIJ_POS]
    dec r9
    shl r9, INSTR_SHIFT
    xor byte [rdx + r9 + Instr.opcode], 1   ; FALSE<->TRUE, NONE<->NOT_NONE
    mov [rdx + r9 + Instr.oparg], eax

    pop r12
    pop rbx
    leave
    ret
END_FUNC opt_insert_jump_back

;; ============================================================================
;; opt_build_targets(rdi = CompUnit *u, rsi = uint8_t *is_target, rdx = uint64_t n)
;;   -> nothing
;; Marks is_target[idx] = 1 for entry (0), every target of a live IF_LABELARG
;; instruction, and every handler target.
;; ============================================================================
DEF_FUNC_BARE_LOCAL opt_build_targets
    ; Zero is_target[0..n]
    xor ecx, ecx
.zero:
    cmp rcx, rdx
    ja .zero_done
    mov byte [rsi + rcx], 0
    inc rcx
    jmp .zero
.zero_done:
    mov byte [rsi], 1                   ; instruction 0 is entry

    mov r8, [rdi + CompUnit.instrs + Buf.data]
    mov r9, [rdi + CompUnit.labels + Buf.data]
    xor ecx, ecx
.scan_i:
    cmp rcx, rdx
    jae .scan_i_done
    mov r10, rcx
    shl r10, INSTR_SHIFT
    cmp byte [r8 + r10 + Instr.opcode], OP_NOP
    je .scan_i_next
    test byte [r8 + r10 + Instr.flags], IF_LABELARG
    jz .scan_i_next
    mov eax, [r8 + r10 + Instr.oparg]
    mov eax, [r9 + rax*4]
    cmp rax, rdx
    ja .scan_i_next
    mov byte [rsi + rax], 1
.scan_i_next:
    inc rcx
    jmp .scan_i
.scan_i_done:

    mov r8, [rdi + CompUnit.handlers + Buf.data]
    mov r10, [rdi + CompUnit.handlers + Buf.len]
    xor ecx, ecx
.scan_h:
    cmp rcx, r10
    jae .done
    imul r11, rcx, Handler_size
    mov eax, [r8 + r11 + Handler.target]
    mov eax, [r9 + rax*4]
    cmp rax, rdx
    ja .scan_h_next
    mov byte [rsi + rax], 1
.scan_h_next:
    inc rcx
    jmp .scan_h
.done:
    ret
END_FUNC opt_build_targets

;; ============================================================================
;; opt_peephole_pass(rdi = CompUnit *u, rsi = uint8_t *is_target) -> rax = changed (0/1)
;; Runs local peephole rules 1..5 in a single scan.
;; ============================================================================
OPP_TGT   equ 32
OPP_N     equ 40
OPP_I     equ 48
OPP_J     equ 56
OPP_K     equ 64
OPP_CHG   equ 72
OPP_WIN      equ 208                    ; 16 qwords (128B) at [rbp-208 .. rbp-80]
OPP_ALLOW_RC equ 216
OPP_FRAME    equ 232                    ; + 3 pushes = 256 (16-aligned)
DEF_FUNC_LOCAL opt_peephole_pass, OPP_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - OPP_TGT], rsi
    mov [rbp - OPP_ALLOW_RC], rdx
    mov r12, [rbx + CompUnit.instrs + Buf.len]
    mov [rbp - OPP_N], r12
    mov qword [rbp - OPP_CHG], 0
    mov qword [rbp - OPP_I], 0

.loop:
    mov rax, [rbp - OPP_I]
    cmp rax, r12
    jae .done
    mov r13, [rbx + CompUnit.instrs + Buf.data]
    mov rcx, rax
    shl rcx, INSTR_SHIFT
    lea r8, [r13 + rcx]
    movzx eax, byte [r8 + Instr.opcode]
    cmp eax, OP_NOP
    je .next

    cmp eax, OP_UNARY_NOT
    je .rule_unot
    cmp eax, OP_LOAD_CONST
    je .rule_load_const
    cmp eax, OP_BUILD_TUPLE
    je .rule_pack_unpack
    cmp eax, OP_SWAP
    je .rule_swap
    jmp .next

; --- Rule 1: UNARY_NOT + POP_JUMP_IF_{FALSE,TRUE} ---
.rule_unot:
    mov rdi, r13
    mov rsi, r12
    mov rdx, [rbp - OPP_I]
    inc rdx
    call opt_next_real
    cmp rax, r12
    jae .next
    mov rcx, [rbp - OPP_TGT]
    cmp byte [rcx + rax], 0
    jne .next
    mov rdx, rax
    shl rdx, INSTR_SHIFT
    lea r9, [r13 + rdx]                 ; instr[j]
    mov rcx, [rbp - OPP_I]
    shl rcx, INSTR_SHIFT
    lea r8, [r13 + rcx]                 ; instr[i]
    mov cx, [r8 + Instr.handler]
    cmp cx, [r9 + Instr.handler]
    jne .next
    movzx ecx, byte [r9 + Instr.opcode]
    cmp ecx, OP_POP_JUMP_IF_FALSE
    je .unot_fuse
    cmp ecx, OP_POP_JUMP_IF_TRUE
    jne .next
.unot_fuse:
    xor byte [r9 + Instr.opcode], 1     ; FALSE <-> TRUE
    mov rdi, r8
    call opt_make_nop
    mov qword [rbp - OPP_CHG], 1
    jmp .next

; --- Rules 2a, 2b, 3: LOAD_CONST k + ... ---
.rule_load_const:
    mov rdi, r13
    mov rsi, r12
    mov rdx, [rbp - OPP_I]
    inc rdx
    call opt_next_real
    cmp rax, r12
    jae .next
    mov [rbp - OPP_J], rax
    mov rcx, [rbp - OPP_TGT]
    cmp byte [rcx + rax], 0
    jne .next

    mov rdx, rax
    shl rdx, INSTR_SHIFT
    lea r9, [r13 + rdx]                 ; instr[j]
    mov rcx, [rbp - OPP_I]
    shl rcx, INSTR_SHIFT
    lea r8, [r13 + rcx]                 ; instr[i]
    mov cx, [r8 + Instr.handler]
    cmp cx, [r9 + Instr.handler]
    jne .next

    movzx eax, byte [r9 + Instr.opcode]
    ; Rule 3: LOAD_CONST k + RETURN_VALUE -> RETURN_CONST k (round 0 only,
    ; matching CPython's optimize_basic_block before CFG block merging)
    cmp eax, OP_RETURN_VALUE
    jne .not_lc_ret
    cmp qword [rbp - OPP_ALLOW_RC], 0
    jne .lc_return
.not_lc_ret:

    ; Rule 2a: LOAD_CONST k + POP_JUMP_IF_*
    mov edi, eax
    call opt_is_pop_jump
    test eax, eax
    jnz .lc_pop_jump

    ; Rule 2b: LOAD_CONST k + COPY 1 + POP_JUMP_IF_{FALSE,TRUE}
    mov rdx, [rbp - OPP_J]
    shl rdx, INSTR_SHIFT
    lea r9, [r13 + rdx]
    cmp byte [r9 + Instr.opcode], OP_COPY
    jne .next
    cmp dword [r9 + Instr.oparg], 1
    jne .next

    mov rdi, r13
    mov rsi, r12
    mov rdx, [rbp - OPP_J]
    inc rdx
    call opt_next_real
    cmp rax, r12
    jae .next
    mov [rbp - OPP_K], rax
    mov rcx, [rbp - OPP_TGT]
    cmp byte [rcx + rax], 0
    jne .next
    mov rdx, rax
    shl rdx, INSTR_SHIFT
    lea r10, [r13 + rdx]                ; instr[k]
    mov rcx, [rbp - OPP_I]
    shl rcx, INSTR_SHIFT
    lea r8, [r13 + rcx]
    mov cx, [r8 + Instr.handler]
    cmp cx, [r10 + Instr.handler]
    jne .next
    movzx ecx, byte [r10 + Instr.opcode]
    cmp ecx, OP_POP_JUMP_IF_FALSE
    je .lc_copy_eval
    cmp ecx, OP_POP_JUMP_IF_TRUE
    jne .next

.lc_copy_eval:
    mov eax, [r8 + Instr.oparg]
    mov rdx, [rbx + CompUnit.consts + Buf.data]
    mov rdi, [rdx + rax*8]
    call opt_const_truthy
    cmp eax, -1
    je .next
    ; Recompute instr[k] opcode
    mov rdx, [rbp - OPP_K]
    shl rdx, INSTR_SHIFT
    lea r10, [r13 + rdx]
    movzx ecx, byte [r10 + Instr.opcode]
    ; Taken if (op == IF_TRUE && truthy) || (op == IF_FALSE && !truthy)
    cmp ecx, OP_POP_JUMP_IF_TRUE
    je .lce_true
    xor eax, 1                          ; flip for IF_FALSE
.lce_true:
    test eax, eax
    jnz .lce_taken

    ; Always NOT taken: need POP_TOP right after instr[k] to kill all 4.
    mov rdi, r13
    mov rsi, r12
    mov rdx, [rbp - OPP_K]
    inc rdx
    call opt_next_real
    cmp rax, r12
    jae .next
    mov rcx, [rbp - OPP_TGT]
    cmp byte [rcx + rax], 0
    jne .next
    mov rdx, rax
    shl rdx, INSTR_SHIFT
    lea r11, [r13 + rdx]                ; instr[m]
    mov rcx, [rbp - OPP_I]
    shl rcx, INSTR_SHIFT
    lea r8, [r13 + rcx]
    mov cx, [r8 + Instr.handler]
    cmp cx, [r11 + Instr.handler]
    jne .next
    cmp byte [r11 + Instr.opcode], OP_POP_TOP
    jne .next

    ; NOP i, j, k, m.
    mov rdi, r8
    call opt_make_nop
    mov rdx, [rbp - OPP_J]
    shl rdx, INSTR_SHIFT
    lea rdi, [r13 + rdx]
    call opt_make_nop
    mov rdx, [rbp - OPP_K]
    shl rdx, INSTR_SHIFT
    lea rdi, [r13 + rdx]
    call opt_make_nop
    mov rdi, r11
    call opt_make_nop
    mov qword [rbp - OPP_CHG], 1
    jmp .next

.lce_taken:
    ; Always TAKEN: keep LOAD_CONST, NOP COPY 1, turn POP_JUMP into JUMP_FORWARD.
    mov rdx, [rbp - OPP_J]
    shl rdx, INSTR_SHIFT
    lea rdi, [r13 + rdx]
    call opt_make_nop
    mov rdx, [rbp - OPP_K]
    shl rdx, INSTR_SHIFT
    lea r10, [r13 + rdx]
    mov byte [r10 + Instr.opcode], OP_JUMP_FORWARD
    and byte [r10 + Instr.flags], ~IF_JREL_BACK
    or byte [r10 + Instr.flags], IF_LABELARG | IF_JREL_FWD | IF_NOFALL
    mov qword [rbp - OPP_CHG], 1
    jmp .next

.lc_return:
    mov byte [r8 + Instr.opcode], OP_RETURN_CONST
    or byte [r8 + Instr.flags], IF_NOFALL
    mov eax, [r9 + Instr.line]
    test eax, eax
    jz .lc_ret_noline
    mov [r8 + Instr.line], eax
    mov eax, [r9 + Instr.end_line]
    mov [r8 + Instr.end_line], eax
    mov eax, [r9 + Instr.col]
    mov [r8 + Instr.col], eax
    mov eax, [r9 + Instr.end_col]
    mov [r8 + Instr.end_col], eax
    and byte [r8 + Instr.flags], ~(IF_NOLINE | IF_LINE0)
.lc_ret_noline:
    mov rdi, r9
    call opt_make_nop
    mov qword [rbp - OPP_CHG], 1
    jmp .next

.lc_pop_jump:
    mov rcx, [rbp - OPP_I]
    shl rcx, INSTR_SHIFT
    lea r8, [r13 + rcx]
    mov rdx, [rbp - OPP_J]
    shl rdx, INSTR_SHIFT
    lea r9, [r13 + rdx]
    mov eax, [r8 + Instr.oparg]
    mov rdx, [rbx + CompUnit.consts + Buf.data]
    mov rdi, [rdx + rax*8]              ; const Value
    movzx ecx, byte [r9 + Instr.opcode]
    cmp ecx, OP_POP_JUMP_IF_NONE
    je .lcp_none
    cmp ecx, OP_POP_JUMP_IF_NOT_NONE
    je .lcp_not_none
    push rcx
    push rcx                            ; 16-byte aligned
    call opt_const_truthy
    pop rcx
    pop rcx
    cmp eax, -1
    je .next
    cmp ecx, OP_POP_JUMP_IF_TRUE
    je .lcp_decide
    xor eax, 1                          ; IF_FALSE
    jmp .lcp_decide
.lcp_none:
    LOAD_NONE rdx
    cmp rdi, rdx
    sete al
    movzx eax, al
    jmp .lcp_decide
.lcp_not_none:
    LOAD_NONE rdx
    cmp rdi, rdx
    setne al
    movzx eax, al
.lcp_decide:
    mov rcx, [rbp - OPP_I]
    shl rcx, INSTR_SHIFT
    lea r8, [r13 + rcx]
    mov rdx, [rbp - OPP_J]
    shl rdx, INSTR_SHIFT
    lea r9, [r13 + rdx]
    ; Preserve r8's source line onto r9 if r9 lacks one (e.g. constant test).
    cmp dword [r9 + Instr.line], 0
    je .lcp_copy_line
    test byte [r9 + Instr.flags], IF_NOLINE
    jz .lcp_line_ok
.lcp_copy_line:
    cmp dword [r8 + Instr.line], 0
    je .lcp_line_ok
    test byte [r8 + Instr.flags], IF_NOLINE
    jnz .lcp_line_ok
    mov edx, [r8 + Instr.line]
    mov [r9 + Instr.line], edx
    mov edx, [r8 + Instr.end_line]
    mov [r9 + Instr.end_line], edx
    mov edx, [r8 + Instr.col]
    mov [r9 + Instr.col], edx
    mov edx, [r8 + Instr.end_col]
    mov [r9 + Instr.end_col], edx
    and byte [r9 + Instr.flags], ~(IF_NOLINE | IF_LINE0)
.lcp_line_ok:
    mov rdi, r8
    call opt_make_nop
    test eax, eax
    jnz .lcp_taken
    mov rdi, r9
    call opt_make_line_nop
    mov qword [rbp - OPP_CHG], 1
    jmp .next
.lcp_taken:
    mov byte [r9 + Instr.opcode], OP_JUMP_FORWARD
    and byte [r9 + Instr.flags], ~IF_JREL_BACK
    or byte [r9 + Instr.flags], IF_LABELARG | IF_JREL_FWD | IF_NOFALL
    mov qword [rbp - OPP_CHG], 1
    jmp .next

; --- Rule 4: BUILD_TUPLE n + UNPACK_SEQUENCE n (n = 1..3) ---
.rule_pack_unpack:
    mov eax, [r8 + Instr.oparg]
    cmp eax, 1
    jb .next
    cmp eax, 3
    ja .next
    mov rdi, r13
    mov rsi, r12
    mov rdx, [rbp - OPP_I]
    inc rdx
    call opt_next_real
    cmp rax, r12
    jae .next
    mov rcx, [rbp - OPP_TGT]
    cmp byte [rcx + rax], 0
    jne .next
    mov rdx, rax
    shl rdx, INSTR_SHIFT
    lea r9, [r13 + rdx]
    mov rcx, [rbp - OPP_I]
    shl rcx, INSTR_SHIFT
    lea r8, [r13 + rcx]
    mov cx, [r8 + Instr.handler]
    cmp cx, [r9 + Instr.handler]
    jne .next
    cmp byte [r9 + Instr.opcode], OP_UNPACK_SEQUENCE
    jne .next
    mov eax, [r8 + Instr.oparg]
    cmp eax, [r9 + Instr.oparg]
    jne .next
    ; Match!
    cmp eax, 1
    je .pu_one
    mov byte [r8 + Instr.opcode], OP_SWAP
    mov rdi, r9
    call opt_make_nop
    mov qword [rbp - OPP_CHG], 1
    jmp .next
.pu_one:
    mov rdi, r8
    call opt_make_nop
    mov rdi, r9
    call opt_make_nop
    mov qword [rbp - OPP_CHG], 1
    jmp .next

; --- Rule 5: Static SWAP n + n * (STORE_FAST | POP_TOP) ---
.rule_swap:
    mov eax, [r8 + Instr.oparg]
    cmp eax, 2
    jb .next
    cmp eax, 16
    ja .next
    mov [rbp - OPP_K], rax              ; n
    movzx r10d, word [r8 + Instr.handler] ; expected handler
    ; Collect n consecutive non-NOP instructions in [rbp - OPP_WIN + idx*8].
    mov rdx, [rbp - OPP_I]
    inc rdx
    xor r11d, r11d                      ; count
.sw_collect:
    cmp r11, [rbp - OPP_K]
    jae .sw_check
    mov rdi, r13
    mov rsi, r12
    call opt_next_real
    cmp rax, r12
    jae .next
    mov rcx, [rbp - OPP_TGT]
    cmp byte [rcx + rax], 0
    jne .next
    mov rdx, rax
    shl rdx, INSTR_SHIFT
    lea r9, [r13 + rdx]
    movzx ecx, word [r9 + Instr.handler]
    cmp ecx, r10d
    jne .next
    movzx ecx, byte [r9 + Instr.opcode]
    cmp ecx, OP_STORE_FAST
    je .sw_ok_op
    cmp ecx, OP_POP_TOP
    jne .next
.sw_ok_op:
    lea rcx, [rbp - OPP_WIN]
    mov [rcx + r11*8], rax
    inc r11
    lea rdx, [rax + 1]
    jmp .sw_collect

.sw_check:
    ; Check conflict between win[0] and win[1..n-1], and win[n-1] and win[0..n-2].
    lea rcx, [rbp - OPP_WIN]
    mov r8, [rcx]                       ; idx0
    shl r8, INSTR_SHIFT
    lea r8, [r13 + r8]                  ; instr0
    mov r11, [rbp - OPP_K]
    dec r11
    mov r9, [rcx + r11*8]               ; idx_last
    shl r9, INSTR_SHIFT
    lea r9, [r13 + r9]                  ; instr_last

    cmp byte [r8 + Instr.opcode], OP_STORE_FAST
    jne .sw_chk_last
    mov eax, [r8 + Instr.oparg]
    mov edx, 1
.sw_c0:
    cmp rdx, [rbp - OPP_K]
    jae .sw_chk_last
    mov r10, [rcx + rdx*8]
    shl r10, INSTR_SHIFT
    cmp byte [r13 + r10 + Instr.opcode], OP_STORE_FAST
    jne .sw_c0_next
    cmp [r13 + r10 + Instr.oparg], eax
    je .next                            ; aliasing STORE_FAST: unsafe
.sw_c0_next:
    inc rdx
    jmp .sw_c0

.sw_chk_last:
    cmp byte [r9 + Instr.opcode], OP_STORE_FAST
    jne .sw_do
    mov eax, [r9 + Instr.oparg]
    xor edx, edx
    mov r11, [rbp - OPP_K]
    dec r11
.sw_cl:
    cmp rdx, r11
    jae .sw_do
    mov r10, [rcx + rdx*8]
    shl r10, INSTR_SHIFT
    cmp byte [r13 + r10 + Instr.opcode], OP_STORE_FAST
    jne .sw_cl_next
    cmp [r13 + r10 + Instr.oparg], eax
    je .next
.sw_cl_next:
    inc rdx
    jmp .sw_cl

.sw_do:
    ; Swap (opcode, oparg) between instr0 (r8) and instr_last (r9).
    mov al, [r8 + Instr.opcode]
    mov dl, [r9 + Instr.opcode]
    mov [r8 + Instr.opcode], dl
    mov [r9 + Instr.opcode], al
    mov eax, [r8 + Instr.oparg]
    mov edx, [r9 + Instr.oparg]
    mov [r8 + Instr.oparg], edx
    mov [r9 + Instr.oparg], eax
    ; NOP the SWAP.
    mov rcx, [rbp - OPP_I]
    shl rcx, INSTR_SHIFT
    lea rdi, [r13 + rcx]
    call opt_make_nop
    mov qword [rbp - OPP_CHG], 1

.next:
    inc qword [rbp - OPP_I]
    jmp .loop

.done:
    mov rax, [rbp - OPP_CHG]
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC opt_peephole_pass

;; ============================================================================
;; opt_jump_pass(rdi = CompUnit *u) -> rax = changed (0/1)
;; Jump-to-jump threading, jump-to-return inlining, fallthrough elimination,
;; and backward-conditional-jump inversion.
;; ============================================================================
OJP_N      equ 32
OJP_I      equ 40
OJP_CHG    equ 48
OJP_LBL    equ 56
OJP_TGT    equ 64
OJP_NOINT  equ 72
OJP_FRAME  equ 72                       ; + 3 pushes = 96 (16-aligned)
DEF_FUNC_LOCAL opt_jump_pass, OJP_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, [rbx + CompUnit.instrs + Buf.len]
    mov [rbp - OJP_N], r12
    mov qword [rbp - OJP_CHG], 0
    mov qword [rbp - OJP_I], 0

.loop:
    mov rax, [rbp - OJP_I]
    cmp rax, r12
    jae .done
    mov r13, [rbx + CompUnit.instrs + Buf.data]
    mov rcx, rax
    shl rcx, INSTR_SHIFT
    lea r8, [r13 + rcx]
    cmp byte [r8 + Instr.opcode], OP_NOP
    je .next
    test byte [r8 + Instr.flags], IF_LABELARG
    jz .next

    ; Follow unconditional-jump chain from instr[i]'s label (max 16 hops).
    mov eax, [r8 + Instr.oparg]
    mov [rbp - OJP_LBL], rax
    xor ecx, ecx
    cmp byte [r8 + Instr.opcode], OP_JUMP_BACKWARD_NO_INTERRUPT
    sete cl
    mov [rbp - OJP_NOINT], rcx

    mov rdx, [rbx + CompUnit.labels + Buf.data]
    mov edx, [rdx + rax*4]
    mov rdi, r13
    mov rsi, r12
    call opt_next_real
    mov [rbp - OJP_TGT], rax

    mov r10d, 16                        ; hop budget
.follow:
    mov rax, [rbp - OJP_TGT]
    cmp rax, r12
    jae .followed
    mov rcx, rax
    shl rcx, INSTR_SHIFT
    movzx edi, byte [r13 + rcx + Instr.opcode]
    call opt_is_uncond_jump
    test eax, eax
    jz .followed
    ; Hop through this unconditional jump only when it has no line number or
    ; carries the same source line as instr[i] (CPython flowgraph.c jump_thread).
    mov rax, [rbp - OJP_TGT]
    mov rcx, rax
    shl rcx, INSTR_SHIFT
    test byte [r13 + rcx + Instr.flags], IF_NOLINE
    jnz .hop_line_ok
    mov edx, [r13 + rcx + Instr.line]
    test edx, edx
    jz .hop_line_ok
    mov r9, [rbp - OJP_I]
    shl r9, INSTR_SHIFT
    test byte [r13 + r9 + Instr.flags], IF_NOLINE
    jnz .followed
    cmp edx, [r13 + r9 + Instr.line]
    jne .followed
.hop_line_ok:
    cmp byte [r13 + rcx + Instr.opcode], OP_JUMP_BACKWARD_NO_INTERRUPT
    je .hop_noint_ok
    mov qword [rbp - OJP_NOINT], 0
.hop_noint_ok:
    mov r9d, [r13 + rcx + Instr.oparg]  ; next label
    mov rdx, [rbx + CompUnit.labels + Buf.data]
    mov edx, [rdx + r9*4]
    mov rdi, r13
    mov rsi, r12
    call opt_next_real
    cmp rax, [rbp - OJP_TGT]
    je .followed                        ; self-loop (e.g. while 1: pass)
    mov [rbp - OJP_LBL], r9
    mov [rbp - OJP_TGT], rax
    dec r10d
    jnz .follow

.followed:
    mov rcx, [rbp - OJP_I]
    shl rcx, INSTR_SHIFT
    lea r8, [r13 + rcx]
    movzx edi, byte [r8 + Instr.opcode]
    call opt_is_uncond_jump
    test eax, eax
    jnz .handle_uncond

    movzx edi, byte [r8 + Instr.opcode]
    call opt_is_pop_jump
    test eax, eax
    jnz .handle_cond

    ; FOR_ITER / SEND: forward-only, can retarget if strictly forward.
    mov rax, [rbp - OJP_LBL]
    cmp eax, [r8 + Instr.oparg]
    je .next
    mov rdx, [rbp - OJP_TGT]
    cmp rdx, [rbp - OJP_I]
    jbe .next
    mov [r8 + Instr.oparg], eax
    mov qword [rbp - OJP_CHG], 1
    jmp .next

.handle_uncond:
    ; 1) Unconditional jump to RETURN_VALUE / RETURN_CONST -> inline return.
    mov rax, [rbp - OJP_TGT]
    cmp rax, r12
    jae .hu_fallthrough
    mov rdx, rax
    shl rdx, INSTR_SHIFT
    movzx ecx, byte [r13 + rdx + Instr.opcode]
    cmp ecx, OP_RETURN_VALUE
    je .hu_ret
    cmp ecx, OP_RETURN_CONST
    jne .hu_fallthrough
.hu_ret:
    ; Only inline RETURN_* when the jump and target will not lose a distinct
    ; source line event: either the jump has no line (adopt target's line),
    ; the target has no line, or both share the same line.
    xor r9d, r9d
    test byte [r8 + Instr.flags], IF_NOLINE
    jnz .hu_ret_have_srcline
    mov r9d, [r8 + Instr.line]
.hu_ret_have_srcline:
    xor r10d, r10d
    test byte [r13 + rdx + Instr.flags], IF_NOLINE
    jnz .hu_ret_have_tgtline
    mov r10d, [r13 + rdx + Instr.line]
.hu_ret_have_tgtline:
    test r9d, r9d
    jz .hu_ret_adopt_line
    test r10d, r10d
    jz .hu_ret_do
    cmp r9d, r10d
    jne .hu_fallthrough
.hu_ret_adopt_line:
    test r10d, r10d
    jz .hu_ret_do
    mov [r8 + Instr.line], r10d
    mov eax, [r13 + rdx + Instr.end_line]
    mov [r8 + Instr.end_line], eax
    mov eax, [r13 + rdx + Instr.col]
    mov [r8 + Instr.col], eax
    mov eax, [r13 + rdx + Instr.end_col]
    mov [r8 + Instr.end_col], eax
    and byte [r8 + Instr.flags], ~(IF_NOLINE | IF_LINE0)
.hu_ret_do:
    mov [r8 + Instr.opcode], cl
    mov eax, [r13 + rdx + Instr.oparg]
    mov [r8 + Instr.oparg], eax
    and byte [r8 + Instr.flags], ~(IF_LABELARG | IF_JREL_FWD | IF_JREL_BACK)
    or byte [r8 + Instr.flags], IF_NOFALL
    mov qword [rbp - OJP_CHG], 1
    jmp .next

.hu_fallthrough:
    ; 2) JUMP_FORWARD targeting next non-NOP -> line-preserving NOP.
    cmp byte [r8 + Instr.opcode], OP_JUMP_FORWARD
    jne .hu_retarget
    mov rdi, r13
    mov rsi, r12
    mov rdx, [rbp - OJP_I]
    inc rdx
    call opt_next_real
    cmp rax, [rbp - OJP_TGT]
    jne .hu_retarget
    mov rdi, r8
    call opt_make_line_nop
    mov qword [rbp - OJP_CHG], 1
    jmp .next

.hu_retarget:
    mov eax, [rbp - OJP_LBL]
    cmp eax, [r8 + Instr.oparg]
    je .next
    mov [r8 + Instr.oparg], eax
    mov rdx, [rbp - OJP_TGT]
    cmp rdx, [rbp - OJP_I]
    ja .hu_fwd
    mov byte [r8 + Instr.opcode], OP_JUMP_BACKWARD
    cmp qword [rbp - OJP_NOINT], 0
    je .hu_back_flags
    mov byte [r8 + Instr.opcode], OP_JUMP_BACKWARD_NO_INTERRUPT
.hu_back_flags:
    and byte [r8 + Instr.flags], ~IF_JREL_FWD
    or byte [r8 + Instr.flags], IF_LABELARG | IF_JREL_BACK | IF_NOFALL
    mov qword [rbp - OJP_CHG], 1
    jmp .next
.hu_fwd:
    mov byte [r8 + Instr.opcode], OP_JUMP_FORWARD
    and byte [r8 + Instr.flags], ~IF_JREL_BACK
    or byte [r8 + Instr.flags], IF_LABELARG | IF_JREL_FWD | IF_NOFALL
    mov qword [rbp - OJP_CHG], 1
    jmp .next

.handle_cond:
    mov eax, [rbp - OJP_LBL]
    cmp eax, [r8 + Instr.oparg]
    je .next
    mov rdx, [rbp - OJP_TGT]
    cmp rdx, [rbp - OJP_I]
    ja .hc_fwd
    ; Final target is BACKWARD: invert POP_JUMP_IF_* and insert JUMP_BACKWARD!
    mov rdi, rbx
    mov rsi, [rbp - OJP_I]
    inc rsi
    mov edx, eax
    call opt_insert_jump_back
    mov qword [rbp - OJP_CHG], 1
    ; instrs grew; restart cleanly in the next outer iteration.
    jmp .done
.hc_fwd:
    mov [r8 + Instr.oparg], eax
    mov qword [rbp - OJP_CHG], 1

.next:
    inc qword [rbp - OJP_I]
    jmp .loop

.done:
    mov rax, [rbp - OJP_CHG]
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC opt_jump_pass

;; ============================================================================
;; opt_dce_compact(rdi = CompUnit *u) -> rax = removed_any (0/1)
;;
;; Marks all instructions reachable from instruction 0 (including exception
;; handler targets for handlers covering reachable instructions), then compacts
;; out all unreachable instructions and all OP_NOPs, remapping labels and
;; Handler.open.
;; ============================================================================
ODC_N      equ 32
ODC_REACH  equ 40                       ; uint8_t[N]
ODC_WORK   equ 48                       ; uint32_t[N]
ODC_HUSED  equ 56                       ; uint8_t[nhandlers]
ODC_REMAP  equ 64                       ; int32_t[N + 1]
ODC_NH     equ 72
ODC_NEWN   equ 80
ODC_FRAME  equ 88                       ; + 3 pushes = 112 (16-aligned)
DEF_FUNC_LOCAL opt_dce_compact, ODC_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, [rbx + CompUnit.instrs + Buf.len]
    mov [rbp - ODC_N], r12
    xor eax, eax
    test r12, r12
    jz .ret_raw

    ; Allocate reach[N], work[N], remap[N+1], hused[nh+1].
    mov rdi, r12
    call ap_malloc
    mov [rbp - ODC_REACH], rax
    mov rdi, r12
    shl rdi, 2
    call ap_malloc
    mov [rbp - ODC_WORK], rax
    lea rdi, [r12 + 1]
    shl rdi, 2
    call ap_malloc
    mov [rbp - ODC_REMAP], rax

    mov rax, [rbx + CompUnit.handlers + Buf.len]
    mov [rbp - ODC_NH], rax
    lea rdi, [rax + 1]
    call ap_malloc
    mov [rbp - ODC_HUSED], rax

    ; Zero reach[] and hused[].
    mov rdi, [rbp - ODC_REACH]
    xor ecx, ecx
.z_reach:
    cmp rcx, r12
    jae .z_reach_done
    mov byte [rdi + rcx], 0
    inc rcx
    jmp .z_reach
.z_reach_done:
    mov rdi, [rbp - ODC_HUSED]
    mov rdx, [rbp - ODC_NH]
    xor ecx, ecx
.z_h:
    cmp rcx, rdx
    ja .z_h_done
    mov byte [rdi + rcx], 0
    inc rcx
    jmp .z_h
.z_h_done:

    ; Seed worklist with entry = 0.
    mov rdi, [rbp - ODC_REACH]
    mov byte [rdi], 1
    mov rsi, [rbp - ODC_WORK]
    mov dword [rsi], 0
    mov r13d, 1                         ; worklist top

.bfs_outer:
    mov r8, [rbx + CompUnit.instrs + Buf.data]
    mov r9, [rbx + CompUnit.labels + Buf.data]
    mov r10, [rbp - ODC_REACH]
    mov r11, [rbp - ODC_WORK]

.bfs_pop:
    test r13, r13
    jz .seed_handlers
    dec r13
    mov eax, [r11 + r13*4]              ; cur idx
    mov rcx, rax
    shl rcx, INSTR_SHIFT
    lea rsi, [r8 + rcx]                 ; Instr*

    ; Mark handler chain active if protected.
    movzx edx, word [rsi + Instr.handler]
    test edx, edx
    jz .bfs_edges
    mov rdi, [rbp - ODC_HUSED]
.mark_hc:
    test edx, edx
    jz .bfs_edges
    dec edx
    cmp byte [rdi + rdx], 0
    jne .bfs_edges                      ; already marked (and ancestors too)
    mov byte [rdi + rdx], 1
    ; Push handler target immediately if not yet reached!
    mov rcx, [rbx + CompUnit.handlers + Buf.data]
    imul rdx, rdx, Handler_size
    mov eax, [rcx + rdx + Handler.target]
    mov eax, [r9 + rax*4]
    cmp rax, r12
    jae .mark_hc_parent
    cmp byte [r10 + rax], 0
    jne .mark_hc_parent
    mov byte [r10 + rax], 1
    mov [r11 + r13*4], eax
    inc r13
.mark_hc_parent:
    mov edx, [rcx + rdx + Handler.parent]
    inc edx                             ; -1 -> 0 (stop)
    jmp .mark_hc

.bfs_edges:
    ; Recompute idx from rsi: idx = (rsi - r8) >> INSTR_SHIFT
    mov rax, rsi
    sub rax, r8
    shr rax, INSTR_SHIFT

    movzx ecx, byte [rsi + Instr.opcode]
    lea rdi, [rel op_meta]
    movzx edx, byte [rdi + rcx*4 + OpMeta.flags]

    ; Taken jump edge?
    test dl, OM_JUMP
    jz .bfs_fall
    mov ecx, [rsi + Instr.oparg]
    mov ecx, [r9 + rcx*4]
    cmp rcx, r12
    jae .bfs_fall
    cmp byte [r10 + rcx], 0
    jne .bfs_fall
    mov byte [r10 + rcx], 1
    mov [r11 + r13*4], ecx
    inc r13

.bfs_fall:
    test dl, OM_NOFALL
    jnz .bfs_pop
    test byte [rsi + Instr.flags], IF_NOFALL
    jnz .bfs_pop
    inc rax
    cmp rax, r12
    jae .bfs_pop
    cmp byte [r10 + rax], 0
    jne .bfs_pop
    mov byte [r10 + rax], 1
    mov [r11 + r13*4], eax
    inc r13
    jmp .bfs_pop

.seed_handlers:
    ; All handler targets were pushed inline above, so worklist is settled!
    ; Count how many instructions will be kept (reachable && opcode != OP_NOP).
    mov r8, [rbx + CompUnit.instrs + Buf.data]
    mov r10, [rbp - ODC_REACH]
    mov r11, [rbp - ODC_REMAP]
    xor ecx, ecx                        ; old idx
    xor edx, edx                        ; new idx
.count:
    cmp rcx, r12
    jae .count_done
    mov [r11 + rcx*4], edx              ; tentative remap (first kept >= rcx)
    cmp byte [r10 + rcx], 0
    je .count_next
    mov rax, rcx
    shl rax, INSTR_SHIFT
    cmp byte [r8 + rax + Instr.opcode], OP_NOP
    jne .count_keep
    cmp dword [r8 + rax + Instr.line], 0
    je .count_next
    test byte [r8 + rax + Instr.flags], IF_NOLINE
    jnz .count_next
.count_keep:
    inc edx
.count_next:
    inc rcx
    jmp .count
.count_done:
    mov [r11 + r12*4], edx
    mov [rbp - ODC_NEWN], rdx
    cmp rdx, r12
    je .no_change                       ; nothing removed!

    ; Compact kept instructions in place.
    xor ecx, ecx
    xor edx, edx
.compact:
    cmp rcx, r12
    jae .compact_done
    cmp byte [r10 + rcx], 0
    je .compact_next
    mov rax, rcx
    shl rax, INSTR_SHIFT
    cmp byte [r8 + rax + Instr.opcode], OP_NOP
    jne .compact_keep
    cmp dword [r8 + rax + Instr.line], 0
    je .compact_next
    test byte [r8 + rax + Instr.flags], IF_NOLINE
    jnz .compact_next
.compact_keep:
    cmp rcx, rdx
    je .compact_adv
    mov rsi, rdx
    shl rsi, INSTR_SHIFT
    mov r9, [r8 + rax]
    mov [r8 + rsi], r9
    mov r9, [r8 + rax + 8]
    mov [r8 + rsi + 8], r9
    mov r9, [r8 + rax + 16]
    mov [r8 + rsi + 16], r9
    mov r9, [r8 + rax + 24]
    mov [r8 + rsi + 24], r9
.compact_adv:
    inc edx
.compact_next:
    inc rcx
    jmp .compact
.compact_done:
    mov [rbx + CompUnit.instrs + Buf.len], rdx

    ; Remap all bound labels.
    mov r8, [rbx + CompUnit.labels + Buf.data]
    mov r9, [rbx + CompUnit.labels + Buf.len]
    xor ecx, ecx
.remap_lbl:
    cmp rcx, r9
    jae .remap_lbl_done
    mov eax, [r8 + rcx*4]
    test eax, eax
    js .remap_lbl_next
    cmp rax, r12
    ja .remap_lbl_end
    mov eax, [r11 + rax*4]
    mov [r8 + rcx*4], eax
    jmp .remap_lbl_next
.remap_lbl_end:
    mov eax, [rbp - ODC_NEWN]
    mov [r8 + rcx*4], eax
.remap_lbl_next:
    inc rcx
    jmp .remap_lbl
.remap_lbl_done:

    ; Determine which handlers still protect at least one kept instruction.
    mov rdi, [rbp - ODC_HUSED]
    mov rdx, [rbp - ODC_NH]
    xor ecx, ecx
.zh2:
    cmp rcx, rdx
    ja .zh2_done
    mov byte [rdi + rcx], 0
    inc rcx
    jmp .zh2
.zh2_done:
    mov r8, [rbx + CompUnit.instrs + Buf.data]
    mov r9, [rbp - ODC_NEWN]
    mov r10, [rbx + CompUnit.handlers + Buf.data]
    xor ecx, ecx
.scan_kept_h:
    cmp rcx, r9
    jae .remap_h
    mov rax, rcx
    shl rax, INSTR_SHIFT
    movzx edx, word [r8 + rax + Instr.handler]
.mark_kept_hc:
    test edx, edx
    jz .skh_next
    dec edx
    cmp byte [rdi + rdx], 0
    jne .skh_next
    mov byte [rdi + rdx], 1
    imul rdx, rdx, Handler_size
    mov edx, [r10 + rdx + Handler.parent]
    inc edx
    jmp .mark_kept_hc
.skh_next:
    inc rcx
    jmp .scan_kept_h

.remap_h:
    mov r8, [rbx + CompUnit.handlers + Buf.data]
    mov r9, [rbp - ODC_NH]
    mov rdi, [rbp - ODC_HUSED]
    mov r10, [rbp - ODC_REACH]
    xor ecx, ecx
.rh_loop:
    cmp rcx, r9
    jae .changed_ret
    imul rsi, rcx, Handler_size
    cmp byte [rdi + rcx], 0
    je .rh_dead
    mov eax, [r8 + rsi + Handler.open]
    cmp rax, r12
    jae .rh_dead
    cmp byte [r10 + rax], 0
    je .rh_dead
    mov eax, [r11 + rax*4]
    mov [r8 + rsi + Handler.open], eax
    jmp .rh_next
.rh_dead:
    mov eax, [rbp - ODC_NEWN]
    mov [r8 + rsi + Handler.open], eax
.rh_next:
    inc rcx
    jmp .rh_loop

.changed_ret:
    mov r13d, 1
    jmp .free_all
.no_change:
    xor r13d, r13d
.free_all:
    mov rdi, [rbp - ODC_REACH]
    call ap_free
    mov rdi, [rbp - ODC_WORK]
    call ap_free
    mov rdi, [rbp - ODC_REMAP]
    call ap_free
    mov rdi, [rbp - ODC_HUSED]
    call ap_free
    mov eax, r13d
.ret_raw:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC opt_dce_compact

;; ============================================================================
;; opt_ir(rdi = Comp *c, rsi = CompUnit *u) -> nothing
;; Entry point called by asm_assemble() right after asm_check_labels().
;; ============================================================================
OIR_ROUNDS equ 32
OIR_TGT    equ 40
OIR_CHG    equ 48
OIR_FRAME  equ 56                       ; + 3 pushes = 80 (16-aligned)
global opt_ir
DEF_FUNC opt_ir, OIR_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rsi                        ; CompUnit *u
    cmp qword [rbx + CompUnit.instrs + Buf.len], 0
    je .done

    mov qword [rbp - OIR_ROUNDS], 6     ; bounded fixpoint rounds
.round:
    mov qword [rbp - OIR_CHG], 0

    ; Allocate is_target[N + 1] for this round's peephole pass.
    mov r12, [rbx + CompUnit.instrs + Buf.len]
    lea rdi, [r12 + 1]
    call ap_malloc
    mov [rbp - OIR_TGT], rax

    mov rdi, rbx
    mov rsi, rax
    mov rdx, r12
    call opt_build_targets

    mov rdi, rbx
    mov rsi, [rbp - OIR_TGT]
    xor edx, edx
    cmp qword [rbp - OIR_ROUNDS], 6
    sete dl
    call opt_peephole_pass
    or [rbp - OIR_CHG], rax

    mov rdi, [rbp - OIR_TGT]
    call ap_free

    mov rdi, rbx
    call opt_jump_pass
    or [rbp - OIR_CHG], rax

    mov rdi, rbx
    call opt_dce_compact
    or [rbp - OIR_CHG], rax

    cmp qword [rbp - OIR_CHG], 0
    je .locals
    dec qword [rbp - OIR_ROUNDS]
    jnz .round

.locals:
    mov rdi, rbx
    call opt_push_cold_blocks
    test eax, eax
    jz .after_cold
    mov rdi, rbx
    call opt_jump_pass
    mov rdi, rbx
    call opt_dce_compact
.after_cold:
    mov rdi, rbx
    call opt_strip_redundant_nops

    mov rdi, rbx
    call opt_locals

.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC opt_ir

;; ============================================================================
;; opt_push_cold_blocks(rdi = CompUnit *u) -> rax = reordered (0/1)
;;
;; Partitions instructions into warm (reachable from entry 0 along normal
;; control-flow edges) followed by cold (reachable only via exception handlers),
;; matching CPython flowgraph.c:push_cold_blocks_to_end.  Cold blocks that fell
;; through into warm code receive an explicit JUMP_BACKWARD, and cold jumps
;; targeting warm code are updated to backward jumps (inverting POP_JUMP_IF_*
;; over an inline JUMP_BACKWARD when needed).
;; ============================================================================
OPC_N      equ 32
OPC_WARM   equ 40
OPC_WORK   equ 48
OPC_REMAP  equ 56
OPC_NEW    equ 64
OPC_OUTLEN equ 72
OPC_ORIGL  equ 80
OPC_CAP    equ 88
OPC_FRAME  equ 104                      ; + 3 pushes = 128 (16-aligned)
DEF_FUNC_LOCAL opt_push_cold_blocks, OPC_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    cmp qword [rbx + CompUnit.handlers + Buf.len], 0
    je .ret0
    mov r12, [rbx + CompUnit.instrs + Buf.len]
    cmp r12, 2
    jb .ret0
    mov [rbp - OPC_N], r12

    mov rdi, r12
    call ap_malloc
    mov [rbp - OPC_WARM], rax
    mov rdi, r12
    shl rdi, 2
    call ap_malloc
    mov [rbp - OPC_WORK], rax
    lea rdi, [r12 + 1]
    shl rdi, 2
    call ap_malloc
    mov [rbp - OPC_REMAP], rax

    ; Zero warm[0..N-1].
    mov rdi, [rbp - OPC_WARM]
    xor ecx, ecx
.z_warm:
    cmp rcx, r12
    jae .z_warm_done
    mov byte [rdi + rcx], 0
    inc rcx
    jmp .z_warm
.z_warm_done:

    ; BFS from entry 0 along normal control flow ONLY (no Handler.target edges).
    mov byte [rdi], 1
    mov r11, [rbp - OPC_WORK]
    mov dword [r11], 0
    mov r13d, 1
    mov r8, [rbx + CompUnit.instrs + Buf.data]
    mov r9, [rbx + CompUnit.labels + Buf.data]
    mov r10, [rbp - OPC_WARM]
.bfs:
    test r13, r13
    jz .bfs_done
    dec r13
    mov eax, [r11 + r13*4]
    mov rcx, rax
    shl rcx, INSTR_SHIFT
    lea rsi, [r8 + rcx]
    test byte [rsi + Instr.flags], IF_NOFALL
    jnz .bfs_lbl
    lea edx, [rax + 1]
    cmp rdx, r12
    jae .bfs_lbl
    cmp byte [r10 + rdx], 0
    jne .bfs_lbl
    mov byte [r10 + rdx], 1
    mov [r11 + r13*4], edx
    inc r13
.bfs_lbl:
    test byte [rsi + Instr.flags], IF_LABELARG
    jz .bfs
    mov edx, [rsi + Instr.oparg]
    mov edx, [r9 + rdx*4]
    cmp rdx, r12
    jae .bfs
    cmp byte [r10 + rdx], 0
    jne .bfs
    mov byte [r10 + rdx], 1
    mov [r11 + r13*4], edx
    inc r13
    jmp .bfs
.bfs_done:

    ; Check if any cold instruction precedes a warm instruction (else nothing to move),
    ; count extra instructions needed in cold pass, and decline if any cold non-jump /
    ; non-pop-jump (e.g. FOR_ITER/SEND) targets warm code.
    xor ecx, ecx                        ; i
    xor edx, edx                        ; seen_cold
    xor eax, eax                        ; need_move
    mov r13, r12                        ; out_cap starts at N
.scan:
    cmp rcx, r12
    jae .scan_done
    cmp byte [r10 + rcx], 0
    jne .scan_warm
    mov edx, 1
    mov rdi, rcx
    shl rdi, INSTR_SHIFT
    lea rsi, [r8 + rdi]
    ; Cold fallthrough into warm i+1 needs one appended JUMP_BACKWARD.
    test byte [rsi + Instr.flags], IF_NOFALL
    jnz .scan_chk_lbl
    lea rdi, [rcx + 1]
    cmp rdi, r12
    jae .scan_chk_lbl
    cmp byte [r10 + rdi], 0
    je .scan_chk_lbl
    inc r13
.scan_chk_lbl:
    test byte [rsi + Instr.flags], IF_LABELARG
    jz .scan_next
    mov edi, [rsi + Instr.oparg]
    mov edi, [r9 + rdi*4]
    cmp rdi, r12
    jae .scan_next
    cmp byte [r10 + rdi], 0
    je .scan_next
    ; Cold IF_LABELARG targets warm instruction.
    push rax
    push rdx
    movzx edi, byte [rsi + Instr.opcode]
    call opt_is_uncond_jump
    test eax, eax
    jnz .scan_lbl_ok
    movzx edi, byte [rsi + Instr.opcode]
    call opt_is_pop_jump
    test eax, eax
    jz .scan_bail_pop
    inc r13                             ; inverted pop-jump + JUMP_BACKWARD
.scan_lbl_ok:
    pop rdx
    pop rax
    jmp .scan_next
.scan_bail_pop:
    pop rdx
    pop rax
    jmp .free_ret0
.scan_warm:
    test edx, edx
    jz .scan_next
    mov eax, 1
.scan_next:
    inc rcx
    jmp .scan
.scan_done:
    test eax, eax
    jz .free_ret0

    mov [rbp - OPC_CAP], r13
    mov rax, [rbx + CompUnit.labels + Buf.len]
    mov [rbp - OPC_ORIGL], rax
    mov rdi, r13
    shl rdi, INSTR_SHIFT
    call ap_malloc
    mov [rbp - OPC_NEW], rax

    ; Pass A: emit all warm instructions in original order.
    mov r8, [rbx + CompUnit.instrs + Buf.data]
    mov r10, [rbp - OPC_WARM]
    mov r11, [rbp - OPC_REMAP]
    mov r9, [rbp - OPC_NEW]
    xor ecx, ecx                        ; old i
    xor edx, edx                        ; out_len
.pass_warm:
    cmp rcx, r12
    jae .pass_warm_done
    cmp byte [r10 + rcx], 0
    je .pw_next
    mov [r11 + rcx*4], edx
    mov rax, rcx
    shl rax, INSTR_SHIFT
    lea rsi, [r8 + rax]
    mov rax, rdx
    shl rax, INSTR_SHIFT
    lea rdi, [r9 + rax]
    mov rax, [rsi]
    mov [rdi], rax
    mov rax, [rsi + 8]
    mov [rdi + 8], rax
    mov rax, [rsi + 16]
    mov [rdi + 16], rax
    mov rax, [rsi + 24]
    mov [rdi + 24], rax
    inc rdx
.pw_next:
    inc rcx
    jmp .pass_warm
.pass_warm_done:
    mov [rbp - OPC_OUTLEN], rdx

    ; Pass B: emit all cold instructions in original order.
    xor r13d, r13d                      ; r13 = old i
.pass_cold:
    cmp r13, r12
    jae .pass_cold_done
    mov r10, [rbp - OPC_WARM]
    cmp byte [r10 + r13], 0
    jne .pc_next
    mov r8, [rbx + CompUnit.instrs + Buf.data]
    mov r11, [rbp - OPC_REMAP]
    mov r9, [rbp - OPC_NEW]
    mov rdx, [rbp - OPC_OUTLEN]
    mov [r11 + r13*4], edx
    mov rax, r13
    shl rax, INSTR_SHIFT
    lea rsi, [r8 + rax]
    mov rax, rdx
    shl rax, INSTR_SHIFT
    lea rdi, [r9 + rax]
    mov rax, [rsi]
    mov [rdi], rax
    mov rax, [rsi + 8]
    mov [rdi + 8], rax
    mov rax, [rsi + 16]
    mov [rdi + 16], rax
    mov rax, [rsi + 24]
    mov [rdi + 24], rax
    inc rdx
    mov [rbp - OPC_OUTLEN], rdx

    ; If cold POP_JUMP_IF_* targets a warm instruction, invert it over an
    ; appended JUMP_BACKWARD to the original label.
    test byte [rsi + Instr.flags], IF_LABELARG
    jz .pc_chk_fall
    movzx edi, byte [rsi + Instr.opcode]
    call opt_is_pop_jump
    test eax, eax
    jz .pc_chk_fall
    mov r8, [rbx + CompUnit.instrs + Buf.data]
    mov rax, r13
    shl rax, INSTR_SHIFT
    lea rsi, [r8 + rax]
    mov ecx, [rsi + Instr.oparg]
    mov rdx, [rbx + CompUnit.labels + Buf.data]
    mov eax, [rdx + rcx*4]
    cmp rax, r12
    jae .pc_chk_fall
    mov r10, [rbp - OPC_WARM]
    cmp byte [r10 + rax], 0
    je .pc_chk_fall
    ; Allocate fresh skip label bound to out_len + 1.
    push rcx
    sub rsp, 8
    mov rdi, rbx
    call cg_label_new                   ; rax = skip_lbl
    add rsp, 8
    pop rcx                             ; orig_target_lbl
    mov rdx, [rbp - OPC_OUTLEN]
    lea edi, [rdx + 1]
    mov r9, [rbx + CompUnit.labels + Buf.data]
    mov [r9 + rax*4], edi
    ; Invert copied POP_JUMP_IF_* at new[out_len - 1] and aim at skip_lbl.
    mov r9, [rbp - OPC_NEW]
    lea rsi, [rdx - 1]
    shl rsi, INSTR_SHIFT
    lea rsi, [r9 + rsi]
    xor byte [rsi + Instr.opcode], 1
    mov [rsi + Instr.oparg], eax
    ; Append JUMP_BACKWARD orig_target_lbl at new[out_len].
    mov rax, rdx
    shl rax, INSTR_SHIFT
    lea rdi, [r9 + rax]
    mov byte [rdi + Instr.opcode], OP_JUMP_BACKWARD
    mov byte [rdi + Instr.flags], IF_LABELARG | IF_JREL_BACK | IF_NOFALL
    mov ax, [rsi + Instr.handler]
    mov [rdi + Instr.handler], ax
    mov [rdi + Instr.oparg], ecx
    mov eax, [rsi + Instr.line]
    mov [rdi + Instr.line], eax
    mov dword [rdi + Instr.offset], 0
    mov eax, [rsi + Instr.end_line]
    mov [rdi + Instr.end_line], eax
    mov eax, [rsi + Instr.col]
    mov [rdi + Instr.col], eax
    mov eax, [rsi + Instr.end_col]
    mov [rdi + Instr.end_col], eax
    mov dword [rdi + Instr.pad], 0
    inc qword [rbp - OPC_OUTLEN]

.pc_chk_fall:
    ; If cold instr[r13] falls through into warm r13 + 1, append explicit JUMP_BACKWARD.
    mov r8, [rbx + CompUnit.instrs + Buf.data]
    mov rax, r13
    shl rax, INSTR_SHIFT
    lea rsi, [r8 + rax]
    test byte [rsi + Instr.flags], IF_NOFALL
    jnz .pc_next
    lea rcx, [r13 + 1]
    cmp rcx, r12
    jae .pc_next
    mov r10, [rbp - OPC_WARM]
    cmp byte [r10 + rcx], 0
    je .pc_next
    mov rdi, rbx
    call cg_label_new                   ; rax = ft_lbl
    mov r11, [rbp - OPC_REMAP]
    lea rcx, [r13 + 1]
    mov edx, [r11 + rcx*4]              ; final index of warm r13 + 1
    mov r9, [rbx + CompUnit.labels + Buf.data]
    mov [r9 + rax*4], edx
    mov r8, [rbx + CompUnit.instrs + Buf.data]
    mov rcx, r13
    shl rcx, INSTR_SHIFT
    lea rsi, [r8 + rcx]
    mov rdx, [rbp - OPC_OUTLEN]
    mov r9, [rbp - OPC_NEW]
    mov rcx, rdx
    shl rcx, INSTR_SHIFT
    lea rdi, [r9 + rcx]
    mov byte [rdi + Instr.opcode], OP_JUMP_BACKWARD
    mov byte [rdi + Instr.flags], IF_LABELARG | IF_JREL_BACK | IF_NOFALL | IF_NOLINE
    mov cx, [rsi + Instr.handler]
    mov [rdi + Instr.handler], cx
    mov [rdi + Instr.oparg], eax
    mov dword [rdi + Instr.line], 0
    mov dword [rdi + Instr.offset], 0
    mov dword [rdi + Instr.end_line], 0
    mov dword [rdi + Instr.col], 0
    mov dword [rdi + Instr.end_col], 0
    mov dword [rdi + Instr.pad], 0
    inc qword [rbp - OPC_OUTLEN]
.pc_next:
    inc r13
    jmp .pass_cold
.pass_cold_done:

    mov rdx, [rbp - OPC_OUTLEN]
    mov r11, [rbp - OPC_REMAP]
    mov [r11 + r12*4], edx

    ; Remap original labels[0..orig_nlabels-1] through remap[].
    mov r9, [rbx + CompUnit.labels + Buf.data]
    mov rcx, [rbp - OPC_ORIGL]
    xor eax, eax
.remap_lbls:
    cmp rax, rcx
    jae .remap_lbls_done
    mov edi, [r9 + rax*4]
    cmp rdi, r12
    ja .rl_next
    mov edi, [r11 + rdi*4]
    mov [r9 + rax*4], edi
.rl_next:
    inc rax
    jmp .remap_lbls
.remap_lbls_done:

    ; Remap Handler.open through remap[].
    mov r8, [rbx + CompUnit.handlers + Buf.data]
    mov rcx, [rbx + CompUnit.handlers + Buf.len]
    xor eax, eax
.remap_h:
    cmp rax, rcx
    jae .remap_h_done
    mov rsi, rax
    imul rsi, rsi, Handler_size
    mov edi, [r8 + rsi + Handler.open]
    cmp rdi, r12
    ja .rh_next
    mov edi, [r11 + rdi*4]
    mov [r8 + rsi + Handler.open], edi
.rh_next:
    inc rax
    jmp .remap_h
.remap_h_done:

    ; Copy new_instrs[0..out_len-1] into u->instrs.
    ; Reset Buf.len before buf_reserve so it reserves out_len total, not len+out_len.
    mov qword [rbx + CompUnit.instrs + Buf.len], 0
    lea rdi, [rbx + CompUnit.instrs]
    mov rsi, [rbp - OPC_OUTLEN]
    call buf_reserve
    mov r13, [rbp - OPC_OUTLEN]
    mov rdi, [rbx + CompUnit.instrs + Buf.data]
    mov rsi, [rbp - OPC_NEW]
    xor ecx, ecx
.copy_back:
    cmp rcx, r13
    jae .copy_back_done
    mov rax, rcx
    shl rax, INSTR_SHIFT
    mov rdx, [rsi + rax]
    mov [rdi + rax], rdx
    mov rdx, [rsi + rax + 8]
    mov [rdi + rax + 8], rdx
    mov rdx, [rsi + rax + 16]
    mov [rdi + rax + 16], rdx
    mov rdx, [rsi + rax + 24]
    mov [rdi + rax + 24], rdx
    inc rcx
    jmp .copy_back
.copy_back_done:

    ; Fix forward/backward direction on unconditional jumps after reordering.
    mov r8, [rbx + CompUnit.instrs + Buf.data]
    mov r9, [rbx + CompUnit.labels + Buf.data]
    xor ecx, ecx
.fix_dir:
    cmp rcx, r13
    jae .fix_dir_done
    mov rax, rcx
    shl rax, INSTR_SHIFT
    lea rsi, [r8 + rax]
    movzx edi, byte [rsi + Instr.opcode]
    call opt_is_uncond_jump
    test eax, eax
    jz .fd_next
    mov eax, [rsi + Instr.oparg]
    mov eax, [r9 + rax*4]
    cmp rax, rcx
    jbe .fd_back
    ; Target is strictly forward -> JUMP_FORWARD.
    mov byte [rsi + Instr.opcode], OP_JUMP_FORWARD
    and byte [rsi + Instr.flags], ~(IF_JREL_BACK)
    or byte [rsi + Instr.flags], IF_LABELARG | IF_JREL_FWD | IF_NOFALL
    jmp .fd_next
.fd_back:
    ; Target is backward (or self) -> JUMP_BACKWARD (keep NO_INTERRUPT if set).
    cmp byte [rsi + Instr.opcode], OP_JUMP_BACKWARD_NO_INTERRUPT
    je .fd_back_flags
    mov byte [rsi + Instr.opcode], OP_JUMP_BACKWARD
.fd_back_flags:
    and byte [rsi + Instr.flags], ~(IF_JREL_FWD)
    or byte [rsi + Instr.flags], IF_LABELARG | IF_JREL_BACK | IF_NOFALL
.fd_next:
    inc rcx
    jmp .fix_dir
.fix_dir_done:

    mov rdi, [rbp - OPC_NEW]
    call ap_free
    mov rdi, [rbp - OPC_REMAP]
    call ap_free
    mov rdi, [rbp - OPC_WORK]
    call ap_free
    mov rdi, [rbp - OPC_WARM]
    call ap_free
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    leave
    ret

.free_ret0:
    mov rdi, [rbp - OPC_REMAP]
    call ap_free
    mov rdi, [rbp - OPC_WORK]
    call ap_free
    mov rdi, [rbp - OPC_WARM]
    call ap_free
.ret0:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC opt_push_cold_blocks

;; ============================================================================
;; opt_strip_redundant_nops(rdi = CompUnit *u) -> nothing
;; Remove line-preserving OP_NOPs whose line is already emitted by an adjacent
;; instruction (prev in same fallthrough run, or next in same handler), matching
;; CPython flowgraph.c:remove_redundant_nops.
;; ============================================================================
OSN_TGT   equ 32
OSN_CHG   equ 40
OSN_FRAME equ 48                        ; + 3 pushes = 72 -> use 56 (+24=80)
DEF_FUNC_LOCAL opt_strip_redundant_nops, 56
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, [rbx + CompUnit.instrs + Buf.len]
    test r12, r12
    jz .done
    lea rdi, [r12 + 1]
    call ap_malloc
    mov [rbp - OSN_TGT], rax
    mov rdi, rbx
    mov rsi, rax
    mov rdx, r12
    call opt_build_targets

    mov r13, [rbx + CompUnit.instrs + Buf.data]
    mov r9, [rbp - OSN_TGT]
    mov qword [rbp - OSN_CHG], 0
    xor ecx, ecx
.loop:
    cmp rcx, r12
    jae .finish
    mov rax, rcx
    shl rax, INSTR_SHIFT
    lea r8, [r13 + rax]
    cmp byte [r8 + Instr.opcode], OP_NOP
    jne .next
    test byte [r8 + Instr.flags], IF_NOLINE
    jnz .next
    mov edx, [r8 + Instr.line]
    test edx, edx
    jz .next
    ; Check previous instruction if this NOP is not a jump/handler target.
    test rcx, rcx
    jz .check_next
    cmp byte [r9 + rcx], 0
    jne .check_next
    lea r10, [r8 - Instr_size]
    test byte [r10 + Instr.flags], IF_NOFALL
    jnz .check_next
    test byte [r10 + Instr.flags], IF_NOLINE
    jnz .check_next
    cmp [r10 + Instr.line], edx
    je .drop
.check_next:
    lea rax, [rcx + 1]
    cmp rax, r12
    jae .next
    lea r10, [r8 + Instr_size]
    mov r11w, [r8 + Instr.handler]
    cmp [r10 + Instr.handler], r11w
    jne .next
    test byte [r10 + Instr.flags], IF_NOLINE
    jnz .transfer_noline
    cmp dword [r10 + Instr.line], 0
    je .transfer_noline
    cmp [r10 + Instr.line], edx
    jne .next
.drop:
    mov rdi, r8
    call opt_make_nop
    mov qword [rbp - OSN_CHG], 1
    jmp .next
.transfer_noline:
    ; Transfer NOP's line onto a following no-line instruction (such as
    ; JUMP_BACKWARD or RETURN_CONST). If the next instruction is a jump target
    ; and is RETURN_CONST, duplicate RETURN_CONST into the NOP slot so each
    ; incoming branch preserves its own line (test_lineno_after_implicit_return).
    cmp byte [r9 + rax], 0
    jne .dup_ret_const
    mov [r10 + Instr.line], edx
    mov eax, [r8 + Instr.end_line]
    mov [r10 + Instr.end_line], eax
    mov eax, [r8 + Instr.col]
    mov [r10 + Instr.col], eax
    mov eax, [r8 + Instr.end_col]
    mov [r10 + Instr.end_col], eax
    and byte [r10 + Instr.flags], ~(IF_NOLINE | IF_LINE0)
    jmp .drop
.dup_ret_const:
    cmp byte [r10 + Instr.opcode], OP_RETURN_CONST
    jne .next
    mov byte [r8 + Instr.opcode], OP_RETURN_CONST
    mov eax, [r10 + Instr.oparg]
    mov [r8 + Instr.oparg], eax
    or byte [r8 + Instr.flags], IF_NOFALL
    mov qword [rbp - OSN_CHG], 1
.next:
    inc rcx
    jmp .loop
.finish:
    ; Basic-block forward line propagation (matching CPython's
    ; flowgraph.c:propagate_line_numbers): within a basic block (reset at
    ; jump/handler targets in OSN_TGT and after IF_NOFALL), propagate the
    ; preceding instruction's line onto synthetic IF_NOLINE exit instructions
    ; (RETURN_CONST and RERAISE 0).  Multi-predecessor / cold-handler exits
    ; (e.g. except* epilogue) start a new basic block with prev_line = 0 and
    ; keep IF_NOLINE (f_lineno == None).
    xor ecx, ecx
    xor r11d, r11d                          ; ptr to prev lined Instr in basic block
.bb_line_loop:
    cmp rcx, r12
    jae .bb_line_done
    cmp byte [r9 + rcx], 0
    je .bb_same_block
    xor r11d, r11d                          ; new basic block at jump/handler target
.bb_same_block:
    mov rax, rcx
    shl rax, INSTR_SHIFT
    lea r8, [r13 + rax]
    test byte [r8 + Instr.flags], IF_LINE0
    jnz .bb_after_instr
    test byte [r8 + Instr.flags], IF_NOLINE
    jnz .bb_is_noline
    mov eax, [r8 + Instr.line]
    test eax, eax
    jz .bb_is_noline
    mov r11, r8
    jmp .bb_after_instr
.bb_is_noline:
    test r11, r11
    jz .bb_after_instr
    movzx eax, byte [r8 + Instr.opcode]
    cmp eax, OP_RETURN_CONST
    je .bb_apply_line
    cmp eax, OP_JUMP_BACKWARD
    je .bb_apply_line
    cmp eax, OP_JUMP_BACKWARD_NO_INTERRUPT
    je .bb_apply_line
    cmp eax, OP_JUMP_FORWARD
    je .bb_apply_line
    cmp eax, OP_POP_EXCEPT
    je .bb_apply_line
    cmp eax, OP_LOAD_CONST
    je .bb_apply_line
    cmp eax, OP_STORE_FAST
    je .bb_apply_line
    cmp eax, OP_STORE_NAME
    je .bb_apply_line
    cmp eax, OP_STORE_DEREF
    je .bb_apply_line
    cmp eax, OP_STORE_GLOBAL
    je .bb_apply_line
    cmp eax, OP_DELETE_FAST
    je .bb_apply_line
    cmp eax, OP_DELETE_NAME
    je .bb_apply_line
    cmp eax, OP_DELETE_DEREF
    je .bb_apply_line
    cmp eax, OP_DELETE_GLOBAL
    je .bb_apply_line
    cmp eax, OP_RERAISE
    jne .bb_after_instr
    cmp dword [r8 + Instr.oparg], 0
    jne .bb_after_instr
.bb_apply_line:
    mov eax, [r11 + Instr.line]
    mov [r8 + Instr.line], eax
    mov eax, [r11 + Instr.end_line]
    mov [r8 + Instr.end_line], eax
    mov eax, [r11 + Instr.col]
    mov [r8 + Instr.col], eax
    mov eax, [r11 + Instr.end_col]
    mov [r8 + Instr.end_col], eax
    and byte [r8 + Instr.flags], ~(IF_NOLINE | IF_LINE0)
.bb_after_instr:
    test byte [r8 + Instr.flags], IF_NOFALL
    jz .bb_next
    xor r11d, r11d
.bb_next:
    inc rcx
    jmp .bb_line_loop
.bb_line_done:

    ; Propagate incoming jump line onto any remaining no-line RETURN_CONST:
    ; - When all jumps targeting it agree on one non-zero line, assign that line.
    ; - When multiple jumps with distinct non-zero lines target it (e.g.
    ;   nested `if` short-circuits jumping to the implicit return), duplicate
    ;   RETURN_CONST at the end of the unit for each lined jump (matching
    ;   CPython flowgraph.c:duplicate_exits_without_lineno).
    xor ecx, ecx
.rc_scan:
    cmp rcx, r12
    jae .rc_done
    mov r13, [rbx + CompUnit.instrs + Buf.data]
    mov rax, rcx
    shl rax, INSTR_SHIFT
    lea r8, [r13 + rax]
    cmp byte [r8 + Instr.opcode], OP_RETURN_CONST
    jne .rc_next
    test byte [r8 + Instr.flags], IF_LINE0
    jnz .rc_next
    test byte [r8 + Instr.flags], IF_NOLINE
    jnz .rc_is_noline
    cmp dword [r8 + Instr.line], 0
    jne .rc_next
.rc_is_noline:
    ; Scan all jumps targeting rcx; record common line in r10d (0=none, -1=conflict)
    xor r10d, r10d
    xor r11d, r11d
.rc_jloop:
    cmp r11, r12
    jae .rc_jdone
    mov rax, r11
    shl rax, INSTR_SHIFT
    lea rdx, [r13 + rax]
    test byte [rdx + Instr.flags], IF_LABELARG
    jz .rc_jnext
    mov eax, [rdx + Instr.oparg]
    mov rsi, [rbx + CompUnit.labels + Buf.data]
    mov eax, [rsi + rax*4]
    cmp rax, rcx
    jne .rc_jnext
    test byte [rdx + Instr.flags], IF_NOLINE
    jnz .rc_conflict
    mov eax, [rdx + Instr.line]
    test eax, eax
    jz .rc_conflict
    test r10d, r10d
    jz .rc_set_l
    cmp r10d, eax
    je .rc_jnext
.rc_conflict:
    mov r10d, -1
    jmp .rc_jdone
.rc_set_l:
    mov r10d, eax
.rc_jnext:
    inc r11
    jmp .rc_jloop
.rc_jdone:
    test r10d, r10d
    jz .rc_next
    jg .rc_apply_single
    ; Conflict: duplicate RETURN_CONST at unit end for each lined jump targeting rcx.
    xor r11d, r11d
.rc_dup_loop:
    cmp r11, r12
    jae .rc_next
    mov r13, [rbx + CompUnit.instrs + Buf.data]
    mov rax, r11
    shl rax, INSTR_SHIFT
    lea rdx, [r13 + rax]
    test byte [rdx + Instr.flags], IF_LABELARG
    jz .rc_dup_next
    mov eax, [rdx + Instr.oparg]
    mov rsi, [rbx + CompUnit.labels + Buf.data]
    mov eax, [rsi + rax*4]
    cmp rax, rcx
    jne .rc_dup_next
    test byte [rdx + Instr.flags], IF_NOLINE
    jnz .rc_dup_next
    mov eax, [rdx + Instr.line]
    test eax, eax
    jz .rc_dup_next
    test byte [rdx + Instr.flags], IF_NOFALL
    jz .rc_dup_append
    ; An unconditional jump: the return goes in its place.  Aimed at a copy at
    ; the end of the unit, a backward jump would have to turn around.
    mov rax, rcx
    shl rax, INSTR_SHIFT
    mov eax, [r13 + rax + Instr.oparg]
    mov [rdx + Instr.oparg], eax
    mov byte [rdx + Instr.opcode], OP_RETURN_CONST
    mov byte [rdx + Instr.flags], IF_NOFALL
    mov qword [rbp - OSN_CHG], 1
    jmp .rc_dup_next
.rc_dup_append:
    ; Append duplicate RETURN_CONST with line = eax, oparg = instr[rcx].oparg
    push rcx
    push r11
    mov rdi, rbx
    call cg_label_new                   ; rax = new label id
    push rax                            ; save new label id
    sub rsp, 8                          ; keep 16-byte stack alignment
    lea rdi, [rbx + CompUnit.instrs]
    mov esi, 1
    call buf_reserve
    add rsp, 8
    pop r8                              ; r8 = new label id
    pop r11
    pop rcx
    mov r13, [rbx + CompUnit.instrs + Buf.data]
    mov r9, [rbx + CompUnit.instrs + Buf.len]
    dec r9                              ; index of the single newly reserved slot
    ; Bind new label r8 -> r9
    mov rsi, [rbx + CompUnit.labels + Buf.data]
    mov [rsi + r8*4], r9d
    ; Fill new RETURN_CONST at instr[r9]
    mov rax, rcx
    shl rax, INSTR_SHIFT
    lea rsi, [r13 + rax]                ; original RETURN_CONST
    mov rax, r11
    shl rax, INSTR_SHIFT
    lea rdx, [r13 + rax]                ; jump instruction
    mov rax, r9
    shl rax, INSTR_SHIFT
    lea rdi, [r13 + rax]                ; new RETURN_CONST
    mov byte [rdi + Instr.opcode], OP_RETURN_CONST
    mov byte [rdi + Instr.flags], IF_NOFALL
    mov ax, [rsi + Instr.handler]
    mov [rdi + Instr.handler], ax
    mov eax, [rsi + Instr.oparg]
    mov [rdi + Instr.oparg], eax
    mov eax, [rdx + Instr.line]
    mov [rdi + Instr.line], eax
    mov eax, [rdx + Instr.end_line]
    mov [rdi + Instr.end_line], eax
    mov eax, [rdx + Instr.col]
    mov [rdi + Instr.col], eax
    mov eax, [rdx + Instr.end_col]
    mov [rdi + Instr.end_col], eax
    ; Retarget jump instruction rdx -> new label r8
    mov [rdx + Instr.oparg], r8d
    mov qword [rbp - OSN_CHG], 1
.rc_dup_next:
    inc r11
    jmp .rc_dup_loop

.rc_apply_single:
    mov [r8 + Instr.line], r10d
    and byte [r8 + Instr.flags], ~(IF_NOLINE | IF_LINE0)
.rc_next:
    inc rcx
    jmp .rc_scan
.rc_done:
    mov rdi, [rbp - OSN_TGT]
    call ap_free
    cmp qword [rbp - OSN_CHG], 0
    je .done
    mov rdi, rbx
    call opt_dce_compact
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC opt_strip_redundant_nops

;; ============================================================================
;; opt_locals(rdi = CompUnit *u) -> nothing
;;
;; Definite-assignment pass choosing LOAD_FAST (unchecked) vs LOAD_FAST_CHECK:
;;   - First 64 locals (0..63): global forward must-be-bound bitmask dataflow
;;     over all normal and exception edges, seeded at entry with all parameters
;;     (argcount + kwonly + varargs + varkw).
;;   - Locals >= 64: intra-basic-block tracking (a prior STORE_FAST or
;;     LOAD_FAST_CHECK in the same basic block allows subsequent LOAD_FAST,
;;     reset at jump/handler targets and basic-block terminators).
;;   - DELETE_FAST, LOAD_FAST_AND_CLEAR, and STORE_FAST with IF_MAYBE_NULL
;;     mark the local unbound.
;; ============================================================================
OL_N       equ 32
OL_IN      equ 40                       ; uint64_t[N]
OL_VIS     equ 48                       ; uint8_t[N]
OL_INQ     equ 56                       ; uint8_t[N]
OL_QUEUE   equ 64                       ; uint32_t[N]
OL_HEAD    equ 72
OL_TAIL    equ 80
OL_NPARAMS equ 88
OL_NLOCALS equ 96
OL_TGT     equ 104                      ; uint8_t[N + 1]
OL_BB      equ 112                      ; uint8_t[nlocals] (only if > 64)
OL_MASK    equ 120
OL_FRAME   equ 136                      ; + 3 pushes = 160 (16-aligned)
DEF_FUNC_LOCAL opt_locals, OL_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, [rbx + CompUnit.instrs + Buf.len]
    mov [rbp - OL_N], r12
    test r12, r12
    jz .ret_raw

    ; Compute parameter count (always occupy localsplus[0..nparams-1]).
    mov eax, [rbx + CompUnit.argcount]
    add eax, [rbx + CompUnit.kwonly]
    mov ecx, [rbx + CompUnit.flags]
    test ecx, CO_VARARGS
    jz .no_va
    inc eax
.no_va:
    test ecx, CO_VARKEYWORDS
    jz .no_kw
    inc eax
.no_kw:
    mov [rbp - OL_NPARAMS], rax

    ; Compute total fast-local count from the unit's scope (if any).
    xor eax, eax
    mov rdi, [rbx + CompUnit.comp]
    test rdi, rdi
    jz .have_nloc
    mov esi, [rbx + CompUnit.scope]
    extern sym_at
    call sym_at
    mov rax, [rax + Scope.localsplus + Buf.len]
.have_nloc:
    mov [rbp - OL_NLOCALS], rax

    ; Allocate dataflow tables.
    mov rdi, r12
    shl rdi, 3
    call ap_malloc
    mov [rbp - OL_IN], rax
    mov rdi, r12
    call ap_malloc
    mov [rbp - OL_VIS], rax
    mov rdi, r12
    call ap_malloc
    mov [rbp - OL_INQ], rax
    lea rdi, [r12 + 1]                  ; circular queue capacity N + 1
    shl rdi, 2
    call ap_malloc
    mov [rbp - OL_QUEUE], rax

    ; Zero vis[] and inq[].
    mov r8, [rbp - OL_VIS]
    mov r9, [rbp - OL_INQ]
    xor ecx, ecx
.z_arr:
    cmp rcx, r12
    jae .z_done
    mov byte [r8 + rcx], 0
    mov byte [r9 + rcx], 0
    inc rcx
    jmp .z_arr
.z_done:

    ; Compute entry_mask for locals 0..63 from nparams.
    mov rcx, [rbp - OL_NPARAMS]
    mov rax, -1
    cmp rcx, 64
    jae .have_emask
    mov eax, 1
    shl rax, cl
    dec rax
.have_emask:

    ; Seed entry 0 in circular queue.
    mov r8, [rbp - OL_IN]
    mov [r8], rax
    mov r8, [rbp - OL_VIS]
    mov byte [r8], 1
    mov r8, [rbp - OL_INQ]
    mov byte [r8], 1
    mov r8, [rbp - OL_QUEUE]
    mov dword [r8], 0
    mov qword [rbp - OL_HEAD], 0
    mov qword [rbp - OL_TAIL], 1

.wl_loop:
    mov rax, [rbp - OL_HEAD]
    cmp rax, [rbp - OL_TAIL]
    je .wl_done
    ; Pop idx from queue[head % N].
    mov rdx, [rbp - OL_QUEUE]
    mov r13d, [rdx + rax*4]
    inc rax
    cmp rax, r12
    jbe .wl_h_ok
    xor eax, eax
.wl_h_ok:
    mov [rbp - OL_HEAD], rax
    mov rdx, [rbp - OL_INQ]
    mov byte [rdx + r13], 0

    ; Load m = in_mask[r13].
    mov rdx, [rbp - OL_IN]
    mov rax, [rdx + r13*8]
    mov [rbp - OL_MASK], rax

    ; 1) Exception edges carry m BEFORE instr[r13] executes.
    mov r8, [rbx + CompUnit.instrs + Buf.data]
    mov rcx, r13
    shl rcx, INSTR_SHIFT
    lea r9, [r8 + rcx]                  ; Instr*
    movzx edx, word [r9 + Instr.handler]
.exc_edge:
    test edx, edx
    jz .transfer
    dec edx
    mov r10, [rbx + CompUnit.handlers + Buf.data]
    imul r11, rdx, Handler_size
    mov eax, [r10 + r11 + Handler.target]
    mov rcx, [rbx + CompUnit.labels + Buf.data]
    mov edi, [rcx + rax*4]              ; target instr idx
    mov rsi, [rbp - OL_MASK]
    push r10
    push r11
    call .propagate
    pop r11
    pop r10
    mov edx, [r10 + r11 + Handler.parent]
    inc edx
    jmp .exc_edge

    ; 2) Apply instr[r13]'s transfer function to OL_MASK (locals 0..63).
.transfer:
    mov r8, [rbx + CompUnit.instrs + Buf.data]
    mov rcx, r13
    shl rcx, INSTR_SHIFT
    lea r9, [r8 + rcx]
    movzx eax, byte [r9 + Instr.opcode]
    mov ecx, [r9 + Instr.oparg]
    cmp ecx, 64
    jae .edges
    mov edx, 1
    shl rdx, cl
    cmp eax, OP_STORE_FAST
    je .tr_store
    cmp eax, OP_LOAD_FAST
    je .tr_set
    cmp eax, OP_LOAD_FAST_CHECK
    je .tr_set
    cmp eax, OP_DELETE_FAST
    je .tr_clear
    cmp eax, OP_LOAD_FAST_AND_CLEAR
    je .tr_clear
    jmp .edges
.tr_store:
    test byte [r9 + Instr.flags], IF_MAYBE_NULL
    jnz .tr_clear
.tr_set:
    or [rbp - OL_MASK], rdx
    jmp .edges
.tr_clear:
    not rdx
    and [rbp - OL_MASK], rdx

    ; 3) Propagate updated OL_MASK to normal successors.
.edges:
    mov r8, [rbx + CompUnit.instrs + Buf.data]
    mov rcx, r13
    shl rcx, INSTR_SHIFT
    lea r9, [r8 + rcx]
    movzx eax, byte [r9 + Instr.opcode]
    lea rdx, [rel op_meta]
    movzx r10d, byte [rdx + rax*4 + OpMeta.flags]

    test r10b, OM_JUMP
    jz .edge_fall
    mov eax, [r9 + Instr.oparg]
    mov rcx, [rbx + CompUnit.labels + Buf.data]
    mov edi, [rcx + rax*4]
    mov rsi, [rbp - OL_MASK]
    push r9
    push r10
    call .propagate
    pop r10
    pop r9

.edge_fall:
    test r10b, OM_NOFALL
    jnz .wl_loop
    test byte [r9 + Instr.flags], IF_NOFALL
    jnz .wl_loop
    lea edi, [r13 + 1]
    mov rsi, [rbp - OL_MASK]
    call .propagate
    jmp .wl_loop

.wl_done:
    ; Rewrite locals 0..63 from in_mask[i].
    mov r8, [rbx + CompUnit.instrs + Buf.data]
    mov r9, [rbp - OL_IN]
    mov r10, [rbp - OL_VIS]
    xor ecx, ecx
.rw64:
    cmp rcx, r12
    jae .check_gt64
    cmp byte [r10 + rcx], 0
    je .rw64_next
    mov rdx, rcx
    shl rdx, INSTR_SHIFT
    movzx eax, byte [r8 + rdx + Instr.opcode]
    cmp eax, OP_LOAD_FAST
    je .rw64_load
    cmp eax, OP_LOAD_FAST_CHECK
    jne .rw64_next
.rw64_load:
    mov eax, [r8 + rdx + Instr.oparg]
    cmp eax, 64
    jae .rw64_next
    mov rsi, [r9 + rcx*8]
    bt rsi, rax
    jc .rw64_unchecked
    mov byte [r8 + rdx + Instr.opcode], OP_LOAD_FAST_CHECK
    jmp .rw64_next
.rw64_unchecked:
    mov byte [r8 + rdx + Instr.opcode], OP_LOAD_FAST
.rw64_next:
    inc rcx
    jmp .rw64

.check_gt64:
    ; Intra-basic-block pass for locals >= 64 (only when nlocals > 64).
    mov rax, [rbp - OL_NLOCALS]
    cmp rax, 64
    jbe .free_all

    lea rdi, [r12 + 1]
    call ap_malloc
    mov [rbp - OL_TGT], rax
    mov rdi, rbx
    mov rsi, rax
    mov rdx, r12
    call opt_build_targets

    mov rdi, [rbp - OL_NLOCALS]
    call ap_malloc
    mov [rbp - OL_BB], rax

    ; Seed entry block: params >= 64 are bound at block 0, rest 0.
    mov rdx, [rbp - OL_NLOCALS]
    mov r8, [rbp - OL_NPARAMS]
    xor ecx, ecx
.bb_init:
    cmp rcx, rdx
    jae .bb_scan
    xor r9d, r9d
    cmp rcx, r8
    setb r9b
    mov [rax + rcx], r9b
    inc rcx
    jmp .bb_init

.bb_scan:
    mov r8, [rbx + CompUnit.instrs + Buf.data]
    mov r9, [rbp - OL_TGT]
    mov r10, [rbp - OL_BB]
    mov r11, [rbp - OL_NLOCALS]
    xor r13d, r13d                      ; i = 0
.bb_loop:
    cmp r13, r12
    jae .bb_done
    test r13, r13
    jz .bb_no_reset
    cmp byte [r9 + r13], 0
    je .bb_no_reset
    ; New basic block starts at target r13: clear bb_bound[64..nlocals-1].
    mov ecx, 64
.bb_clr1:
    cmp rcx, r11
    jae .bb_no_reset
    mov byte [r10 + rcx], 0
    inc rcx
    jmp .bb_clr1
.bb_no_reset:
    mov rdx, r13
    shl rdx, INSTR_SHIFT
    lea rsi, [r8 + rdx]
    movzx eax, byte [rsi + Instr.opcode]
    mov ecx, [rsi + Instr.oparg]
    cmp rcx, 64
    jb .bb_end_chk
    cmp rcx, r11
    jae .bb_end_chk

    cmp eax, OP_STORE_FAST
    je .bb_store
    cmp eax, OP_DELETE_FAST
    je .bb_del
    cmp eax, OP_LOAD_FAST_AND_CLEAR
    je .bb_del
    cmp eax, OP_LOAD_FAST
    je .bb_load
    cmp eax, OP_LOAD_FAST_CHECK
    jne .bb_end_chk
.bb_load:
    cmp byte [r10 + rcx], 0
    jne .bb_load_ok
    mov byte [rsi + Instr.opcode], OP_LOAD_FAST_CHECK
    mov byte [r10 + rcx], 1             ; checked load guarantees bound after
    jmp .bb_end_chk
.bb_load_ok:
    mov byte [rsi + Instr.opcode], OP_LOAD_FAST
    jmp .bb_end_chk
.bb_store:
    test byte [rsi + Instr.flags], IF_MAYBE_NULL
    jnz .bb_del
    mov byte [r10 + rcx], 1
    jmp .bb_end_chk
.bb_del:
    mov byte [r10 + rcx], 0

.bb_end_chk:
    ; If instr ends the basic block (jump or nofall), reset for next instr.
    lea rdx, [rel op_meta]
    movzx ecx, byte [rdx + rax*4 + OpMeta.flags]
    test cl, OM_JUMP | OM_NOFALL
    jnz .bb_reset_after
    test byte [rsi + Instr.flags], IF_NOFALL
    jz .bb_next
.bb_reset_after:
    mov ecx, 64
.bb_clr2:
    cmp rcx, r11
    jae .bb_next
    mov byte [r10 + rcx], 0
    inc rcx
    jmp .bb_clr2
.bb_next:
    inc r13
    jmp .bb_loop

.bb_done:
    mov rdi, [rbp - OL_BB]
    call ap_free
    mov rdi, [rbp - OL_TGT]
    call ap_free

.free_all:
    mov rdi, [rbp - OL_IN]
    call ap_free
    mov rdi, [rbp - OL_VIS]
    call ap_free
    mov rdi, [rbp - OL_INQ]
    call ap_free
    mov rdi, [rbp - OL_QUEUE]
    call ap_free

.ret_raw:
    pop r13
    pop r12
    pop rbx
    leave
    ret

; Local helper: .propagate(edi = target_idx, rsi = mask)
; Intersects mask into in_mask[target_idx] and enqueues if newly visited or changed.
.propagate:
    cmp rdi, r12
    jae .p_done
    mov rax, [rbp - OL_VIS]
    mov rcx, [rbp - OL_IN]
    cmp byte [rax + rdi], 0
    jne .p_merge
    mov byte [rax + rdi], 1
    mov [rcx + rdi*8], rsi
    jmp .p_enqueue
.p_merge:
    mov rax, [rcx + rdi*8]
    and rsi, rax
    cmp rsi, rax
    je .p_done
    mov [rcx + rdi*8], rsi
.p_enqueue:
    mov rax, [rbp - OL_INQ]
    cmp byte [rax + rdi], 0
    jne .p_done
    mov byte [rax + rdi], 1
    mov rax, [rbp - OL_TAIL]
    mov rcx, [rbp - OL_QUEUE]
    mov [rcx + rax*4], edi
    inc rax
    cmp rax, r12
    jbe .p_t_ok
    xor eax, eax
.p_t_ok:
    mov [rbp - OL_TAIL], rax
.p_done:
    ret
END_FUNC opt_locals

