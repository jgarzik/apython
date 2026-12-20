#!/usr/bin/env python3
"""Static checks over the assembly for bug classes that are invisible at
assembly time and expensive to find at runtime.

All checks run tree-wide over every hand-written .asm file in src/ (plus
header checks over src/include/*.inc and src/compiler/compiler.inc).
Each check_* function's docstring states the rule it enforces;
doc/asm-style.md teaches the conventions behind them.

Run standalone, or as part of `make check`.
"""
import re, sys, glob, os
from collections import deque

# .../src/compiler/lint.py -> the repo root is three levels up.
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
R64 = (r'\b(?:rax|rbx|rcx|rdx|rsi|rdi|rbp|rsp|r8|r9|r10|r11|r12|r13|r14|r15)\b')

def dword_fields(paths):
    """Struct fields declared `resd 1`, as "Struct.field"."""
    out = set()
    for p in paths:
        src = open(p).read()
        for m in re.finditer(r'struc\s+(\w+)(.*?)endstruc', src, re.S):
            st, body = m.group(1), m.group(2)
            if re.search(r'^\s*OB_HEAD\b', body, re.M):
                for hf in ('ob_ref_local', 'ob_ref_shared', 'ob_tid', 'ob_mutex'):
                    out.add("%s.%s" % (st, hf))
            for f in re.finditer(r'^\s*\.(\w+):\s*resd\s+1\s*(?:;.*)?$', body, re.M):
                out.add("%s.%s" % (st, f.group(1)))
    return out

def check_no_raw_ob_head(paths):
    """Object structs must use OB_HEAD instead of pasting the 5 header fields."""
    bad = []
    for p in paths:
        src = open(p).read()
        for m in re.finditer(r'struc\s+(\w+)(.*?)endstruc', src, re.S):
            st, body = m.group(1), m.group(2)
            if re.search(r'^\s*\.ob_ref_local:\s*resd\s+1', body, re.M):
                line = src[:m.start()].count('\n') + 1
                bad.append((p, line,
                            "struc %s expands object header by hand" % st,
                            "use OB_HEAD instead of repeating .ob_ref_local..ob_type"))
    return bad

def check_field_widths(files, fields):
    """A `resd 1` struct field is read or written at 32-bit width: a 64-bit load
    reads the neighbouring field into the upper half, and a 64-bit store
    clobbers the neighbouring field."""
    bad = []
    if not fields:
        return bad
    read_re = re.compile(
        r'\s*(?:mov|add|sub|or|and|xor|cmp|test|adc|sbb|imul|cmov[a-z]+)\s+(%s)\s*,'
        r'\s*(?:qword\s+)?\[([^\]]+)\]' % R64)
    write_qword_re = re.compile(
        r'\s*(?:mov|add|sub|or|and|xor|cmp|test|adc|sbb|xchg)\s+qword\s+\[([^\]]+)\]\s*,')
    write_unary_qword_re = re.compile(
        r'\s*(?:inc|dec|neg|not)\s+qword\s+\[([^\]]+)\]')
    write_r64_re = re.compile(
        r'\s*(?:mov|add|sub|or|and|xor|cmp|test|adc|sbb|xchg)\s+(?:qword\s+)?\[([^\]]+)\]\s*,'
        r'\s*(%s)\b' % R64)
    field_re = re.compile(
        r'\b(?:' + '|'.join(re.escape(f) for f in sorted(fields)) + r')\b')
    for path in files:
        for n, line in enumerate(open(path), 1):
            code = line.split(';')[0]
            m = read_re.match(code)
            if m:
                for fm in field_re.finditer(m.group(2)):
                    bad.append((path, n, "64-bit read of 4-byte field %s" % fm.group(0), code.strip()))
                continue
            mw = write_qword_re.match(code) or write_unary_qword_re.match(code) or write_r64_re.match(code)
            if mw:
                for fm in field_re.finditer(mw.group(1)):
                    bad.append((path, n, "64-bit write to 4-byte field %s" % fm.group(0), code.strip()))
    return bad

def check_tailjumps(files):
    """A DEF_FUNC pushes rbp; tail-jumping out of one without `leave` leaks that frame.

    `DEF_FUNC f / ... / jmp g / END_FUNC` without a preceding `leave` returns
    through g's `leave; ret`, corrupting the caller's stack.  Tail-jumps are
    valid from DEF_FUNC_BARE, from DEF_FUNC after `leave`, from a local
    subroutine inside a function, or to a NORETURN target.
    """
    all_defs = set()
    srcs = {}
    for p in files:
        s = open(p).read()
        srcs[p] = s
        all_defs.update(re.findall(r'^DEF_FUNC(?:_BARE_LOCAL|_BARE|_LOCAL)?\s+(\w+)\b', s, re.M))
    bad = []
    for path in files:
        src = srcs[path]
        for m in re.finditer(r'^(DEF_FUNC(?:_LOCAL)?)\s+(\w+)(?:\s*,[^\n]*)?$(.*?)^END_FUNC',
                             src, re.M | re.S):
            name, body = m.group(2), m.group(3)
            # Local labels defined and called inside this function are local
            # subroutines (entered via `call`, never pushing rbp).
            local_labels = set(re.findall(r'^(\.?\w+):', body, re.M))
            called_locals = {
                cm.group(1)
                for cm in re.finditer(r'^\s*call\s+(\.?\w+)\b', body, re.M)
                if cm.group(1) in local_labels
            }
            lines = body.splitlines()
            in_local_sub = False
            saw_leave = False
            for line in lines:
                code = line.split(';')[0].strip()
                if not code:
                    continue
                lm = re.match(r'^(\.?\w+):$', code)
                if lm:
                    if lm.group(1) in called_locals:
                        in_local_sub = True
                    saw_leave = False
                    continue
                if code == 'leave':
                    saw_leave = True
                    continue
                if re.match(r'^(?:ret|DISPATCH(?:_SKIP)?)\b', code):
                    saw_leave = False
                    continue
                jm = re.match(r'^jmp\s+([a-z_][a-z0-9_]*)$', code)
                if jm:
                    target = jm.group(1)
                    if not in_local_sub and not saw_leave \
                       and target not in NORETURN and target in all_defs:
                        bad.append((path, 0,
                                    "%s tail-jumps to %s without `leave`" % (name, target),
                                    "emit `leave` first or use DEF_FUNC_BARE"))
                    saw_leave = False
    return bad

# Functions that never return to their caller.  Jumping to one of these is an
# unwind or an abort, not a tail call, so the caller's frame is irrelevant.
NORETURN = frozenset((
    'eval_exception_unwind',
    'raise_exception',
    'raise_exception_obj',
    'raise_type_error_with_name',
    'raise_type_error_with_typename',
    'raise_not_callable_error',
    'raise_callable_arg',
    'raise_no_attribute',
    'unpack_bad_type',
    'fatal_error',
    'error_unimplemented_opcode',
))

def check_section(files):
    """A function defined while a data section is current lands in that section.

    NASM is happy to emit code into .rodata, and it links; the fault comes when
    something calls it and the CPU refuses to execute non-executable memory.
    The symptom is a SIGSEGV on the function's own `push rbp`, which looks like
    stack corruption and is not.
    """
    bad = []
    for path in files:
        section = 'text'
        for n, line in enumerate(open(path), 1):
            code = line.split(';')[0].strip()
            m = re.match(r'section\s+\.(\w+)', code)
            if m:
                section = m.group(1)
                continue
            if re.match(r'(DEF_FUNC|DEF_FUNC_BARE|DEF_FUNC_LOCAL|DEF_FUNC_BARE_LOCAL)\b', code) \
               and section != 'text':
                bad.append((path, n,
                            "function defined while section .%s is current" % section,
                            "add `section .text` before it"))
    return bad

def check_bss_align(files):
    """`align` in section .bss emits `nop` padding instead of reserving space.

    When `$ - $$` is not already aligned, NASM warns and ignores the padding.
    Use `alignb` inside `section .bss`.
    """
    bad = []
    for path in files:
        section = 'text'
        in_struc = False
        for n, line in enumerate(open(path), 1):
            code = line.split(';')[0].strip()
            if not code:
                continue
            if re.match(r'^struc\b', code):
                in_struc = True
                continue
            if re.match(r'^endstruc\b', code):
                in_struc = False
                continue
            if in_struc:
                continue
            m = re.match(r'^section\s+\.(\w+)', code)
            if m:
                section = m.group(1)
                continue
            if section == 'bss' and re.match(r'^align\b', code):
                bad.append((path, n,
                            "`align` used inside section .bss",
                            "use `alignb` instead: %s" % code))
    return bad

CALLEE_SAVED = ('rbx', 'r12', 'r13', 'r14', 'r15')
# Every name that writes a callee-saved register: a 32-bit write zero-extends
# into the whole register, and an 8/16-bit one changes part of it.
SAVED_CANON = {a: r for r, al in (('rbx', ('rbx', 'ebx', 'bx', 'bl', 'bh')),
                                  ('r12', ('r12', 'r12d', 'r12w', 'r12b')),
                                  ('r13', ('r13', 'r13d', 'r13w', 'r13b')),
                                  ('r14', ('r14', 'r14d', 'r14w', 'r14b')),
                                  ('r15', ('r15', 'r15d', 'r15w', 'r15b')))
               for a in al}
SAVED_ALIAS = '|'.join(sorted(SAVED_CANON, key=len, reverse=True))

def check_callee_saved(files):
    """A return path that does not restore every callee-saved register.

    The SysV ABI makes rbx and r12-r15 the caller's to keep.  Every function
    opens with a run of pushes and closes each return with the mirroring run
    of pops (or reloads from its own rbp frame).  A function with local
    subroutines called via `call <local_label>` is skipped, because those
    subroutines have their own `ret`s.
    """
    bad = []
    for path in files:
        src = open(path).read()
        for m in re.finditer(r'^(DEF_FUNC(?:_LOCAL|_BARE_LOCAL|_BARE)?)\s+(\w+)([^\n]*)$(?:(.*?)^END_FUNC)',
                             src, re.M | re.S):
            name, hdr_rest, body = m.group(2), m.group(3), m.group(4)
            if 'lint: callee-saved' in hdr_rest:
                continue
            code = [l.split(';')[0].strip() for l in body.splitlines()]
            code = [c for c in code if c and not c.endswith(':')]
            entry = []
            for c in code:
                pm = re.match(r'push\s+(%s)$' % '|'.join(CALLEE_SAVED), c)
                if pm:
                    entry.append(pm.group(1))
                elif c.startswith('push '):
                    continue                    # a scratch push, not a save
                else:
                    break
            if not entry:
                continue
            local_labels = set(re.findall(r'^(\.?\w+):', body, re.M))
            if any(cm.group(1) in local_labels
                   for cm in re.finditer(r'^\s*call\s+(\.?\w+)\b', body, re.M)):
                continue                        # has local subroutines
            for i, c in enumerate(code):
                if not re.match(r'ret\b', c):
                    continue
                got = []
                j = i - 1
                while j >= 0 and got != entry:
                    prev = code[j]
                    om = re.match(r'pop\s+(%s)$' % '|'.join(CALLEE_SAVED), prev)
                    rm = re.match(r'mov\s+(%s)\s*,\s*\[rbp\s*-' % '|'.join(CALLEE_SAVED), prev)
                    if om:
                        got.append(om.group(1))
                    elif rm:
                        got.append(rm.group(1))
                    elif prev == 'leave' or re.match(
                            r'(?:mov|add|sub|xor|lea|test|cmp|movzx|movsxd|or|and|'
                            r'V_PACK_I64|RET_NULL|RET_NONE|RET_TRUE|RET_FALSE|LOAD_NONE|INCREF)\b', prev):
                        pass                    # result setup or frame teardown
                    else:
                        break
                    j -= 1
                if got != entry:
                    bad.append((path, 0,
                                "%s returns without restoring %s"
                                % (name, ", ".join(r for r in entry if r not in got) or "them in order"),
                                "entry pushes %s; this return pops %s"
                                % (" ".join(entry), " ".join(reversed(got)) or "nothing")))
                    break
    return bad

def check_saved_writes(files):
    """A function that writes a callee-saved register it never saved.

    Opcode handlers (the dispatch table in src/eval.asm) and eval.asm itself
    follow the VM register convention rather than SysV callee-saved rules and
    are exempt.  Internal helpers with a custom register-returning ABI may opt
    out with `; lint: callee-saved` on their DEF_FUNC line.
    """
    handlers = set(re.findall(r'^\s*dq\s+(op_\w+)', open('src/eval.asm').read(),
                              re.M))
    bad = []
    for path in files:
        if path == 'src/eval.asm':
            continue
        src = open(path).read()
        for m in re.finditer(r'^(DEF_FUNC(?:_LOCAL|_BARE_LOCAL|_BARE)?)\s+(\w+)([^\n]*)$(?:(.*?)^END_FUNC)',
                             src, re.M | re.S):
            name, hdr_rest, body = m.group(2), m.group(3), m.group(4)
            if name in handlers or 'lint: callee-saved' in hdr_rest:
                continue
            stripped = "\n".join(l.split(';')[0] for l in body.splitlines())
            saved = set(re.findall(r'^\s*push\s+(%s)\s*$' % '|'.join(CALLEE_SAVED),
                                   stripped, re.M))
            saved |= set(re.findall(r'^\s*mov\s+\[rbp\s*-[^\]]+\]\s*,\s*(%s)\s*$'
                                    % '|'.join(CALLEE_SAVED), stripped, re.M))
            for wm in re.finditer(
                    r'^\s*(?:mov|lea|add|sub|xor|or|and|inc|dec|movzx|movsx|movsxd|imul|'
                    r'shl|shr|sar|rol|ror|adc|sbb|bswap|pop|not|neg|cmov[a-z]+|set[a-z]+|'
                    r'xchg)\s+(%s)\s*(?:,|$)|^\s*xchg\s+\w+\s*,\s*(%s)\s*$'
                    % (SAVED_ALIAS, SAVED_ALIAS), stripped, re.M):
                reg = SAVED_CANON[wm.group(1) or wm.group(2)]
                if reg not in saved:
                    bad.append((path, 0,
                                "%s writes %s without saving it" % (name, reg),
                                wm.group(0).strip()))
                    break
    return bad

# Macros that expand to a `call`, so a function containing one is subject to
# the alignment rule even if it has no literal `call` line.
CALL_MACROS = ('DECREF', 'DECREF_REG', 'DECREF_OBJ', 'DECREF_V', 'XDECREF_V',
               'DECREF_VM', 'DECREF_REG_VM', 'DECREF_OBJ_VM', 'DECREF_V_VM', 'XDECREF_V_VM',
               'MODULE_ADD_FUNC', 'MRO_NEXT',
               'RAISE', 'REQUIRE_SELF', 'REQUIRE_SELF_BARE', 'SET_EXC', 'FAIL',
               'NO_KEYWORDS_RET', 'NO_KEYWORDS_TP_INIT_RET',
               'OBJ_LOCK', 'OBJ_UNLOCK', 'OBJ_LOCK2', 'OBJ_UNLOCK2',
               'RT_LOCK', 'RT_UNLOCK', 'RT_LOCK_GATED', 'RT_UNLOCK_GATED',
               'IC_READ_LOCK_VM', 'IC_READ_UNLOCK_VM',
               'ALLOW_THREADS_BEGIN', 'ALLOW_THREADS_END', 'BLOCKING_CALL',
               'VISIT_PTR', 'VISIT_V', 'V_PACK_I64')
CALLS_RE = r'^\s*(?:call\s|(?:%s)\b)' % '|'.join(CALL_MACROS)


# Call-expanding macros whose slow paths call ordinary SysV functions without
# realigning rsp (as opposed to ABI: preserve helpers like *_p / obj_incref).
BARE_ALIGNED_MACROS = (
    'DECREF', 'DECREF_REG', 'DECREF_OBJ', 'DECREF_V', 'XDECREF_V',
    'DECREF_VM', 'DECREF_REG_VM', 'DECREF_OBJ_VM', 'DECREF_V_VM', 'XDECREF_V_VM',
    'DECREF_V_LEAF', 'DECREF_OBJ_LEAF',
    'MODULE_ADD_FUNC', 'MODULE_ADD_FUNC_KW',
    'RAISE', 'REQUIRE_SELF', 'SET_EXC', 'FAIL',
    'NO_KEYWORDS_RET', 'NO_KEYWORDS_TP_INIT_RET',
    'ALLOW_THREADS_BEGIN', 'ALLOW_THREADS_END', 'BLOCKING_CALL',
    'VISIT_PTR', 'VISIT_V', 'VPUSH_INT',
)
_BARE_ALIGNED_RE = re.compile(r'^(?:%s)\b' % '|'.join(BARE_ALIGNED_MACROS))
_CFG_JCC_RE = re.compile(
    r'^(?:j(?:e|ne|z|nz|a|ae|b|be|g|ge|l|le|s|ns|o|no|c|nc|p|np|pe|po|cxz|ecxz|rcxz))\s+(\.?\w+)')
_CFG_JMP_RE = re.compile(r'^jmp\s+(\.?\w+)')
_CALLER_SAVED = frozenset(('rax', 'rcx', 'rdx', 'rsi', 'rdi', 'r8', 'r9', 'r10', 'r11'))


def _find_preserve_helpers(files):
    """Collect function names marked `;; ABI: preserve` in docblocks."""
    found = set()
    scan = set(files)
    # Include src/ when running on a single fixture so calls to tree helpers resolve.
    if os.path.isdir('src'):
        scan |= set(glob.glob('src/**/*.asm', recursive=True))
    for path in sorted(scan):
        lines = open(path).read().splitlines()
        for i, line in enumerate(lines):
            m = re.match(r'^DEF_FUNC(?:_LOCAL|_BARE_LOCAL|_BARE)?\s+(\w+)', line)
            if not m:
                continue
            j = i - 1
            while j >= 0:
                s = lines[j].strip()
                if (not s or s.startswith(('global ', 'extern ', 'align '))
                        or re.match(r'^\w+\s+equ\b', s)
                        or (s.startswith(';') and not s.startswith(';;'))):
                    j -= 1
                    continue
                break
            while j >= 0 and lines[j].startswith(';;'):
                if re.match(r'^;;\s*ABI:\s*preserve\b', lines[j]):
                    found.add(m.group(1))
                    break
                j -= 1
    return found


def _find_handler_targets():
    """Handlers in eval.asm dispatch tables plus external bare targets jumped from handlers."""
    handlers = {'eval_dispatch', 'eval_hook_thunk', 'eval_exception_unwind', 'eval_s1_hook_thunk'}
    if os.path.isfile('src/eval.asm'):
        ev = open('src/eval.asm').read()
        for tbl in ('opcode_table', 'opcode_table_s1'):
            m = re.search(r'^%s:(.*?)(?:\n\S|\Z)' % tbl, ev, re.M | re.S)
            if m:
                handlers |= set(re.findall(r'dq\s+(op_\w+)', m.group(1)))
    targets = set(handlers)
    for path in sorted(glob.glob('src/opcodes/*.asm')) + (['src/eval.asm'] if os.path.isfile('src/eval.asm') else []):
        txt = open(path).read()
        for m in re.finditer(r'^\s*j[a-z]+\s+([a-zA-Z_]\w*)\b', txt, re.M):
            targets.add(m.group(1))
    return handlers, targets


def _check_bare_alignment(path, name, body, consts, preserve, base_line):
    """Walk the intra-function CFG of a call-entered DEF_FUNC_BARE* function,
    tracking rsp % 16 across mid-body pushes, pops, sub/add rsp, and macros."""
    insns = []
    labels = {}
    for off, line in enumerate(body.splitlines(), 1):
        s = line.split(';')[0].strip()
        if not s or s.startswith('%'):
            continue
        lm = re.match(r'^(\.?\w+):(.*)$', s)
        if lm:
            labels[lm.group(1)] = len(insns)
            rest = lm.group(2).strip()
            if rest:
                insns.append((base_line + off, rest))
        else:
            insns.append((base_line + off, s))
    if not insns:
        return []

    seen = set()
    q = deque([(0, 8)])
    bad = []
    reported = set()
    while q:
        pc, par = q.popleft()
        if pc < 0 or pc >= len(insns) or (pc, par) in seen:
            continue
        seen.add((pc, par))
        ln, s = insns[pc]
        if (re.match(r'^NORETURN_ALIGN\b', s)
                or re.match(r'^and\s+rsp\s*,\s*(?:-16|~15)\b', s)):
            q.append((pc + 1, 0))
            continue
        if re.match(r'^(?:push\s+|pushf|pushfq|pop\s+|popf|popfq|SAVE_EVAL_REGS|RESTORE_EVAL_REGS)\b', s):
            q.append((pc + 1, (par + 8) % 16 if par is not None else None))
            continue
        sm = re.match(r'^(sub|add)\s+rsp\s*,\s*(.+)$', s)
        if sm:
            try:
                val = eval(sm.group(2), {"__builtins__": {}}, dict(consts))
                npar = (par + val) % 16 if par is not None else None
            except Exception:
                npar = None
            q.append((pc + 1, npar))
            continue
        if re.match(r'^lea\s+rsp\s*,', s):
            lm2 = re.match(r'^lea\s+rsp\s*,\s*\[\s*rsp\s*([+-])\s*(.+)\s*\]$', s)
            if lm2:
                try:
                    val = eval(lm2.group(2), {"__builtins__": {}}, dict(consts))
                    npar = (par + val) % 16 if par is not None else None
                except Exception:
                    npar = None
            else:
                npar = None
            q.append((pc + 1, npar))
            continue
        if re.match(r'^mov\s+rsp\s*,', s):
            q.append((pc + 1, None))
            continue
        if re.match(r'^(?:ret|ud2|hlt|DISPATCH|DISPATCH_S1|DISPATCH_SKIP|DISPATCH_S1_SKIP)\b', s):
            continue
        if re.match(r'^REQUIRE_SELF_BARE\b', s):
            if par == 0 and ln not in reported:
                reported.add(ln)
                bad.append((path, ln,
                            "REQUIRE_SELF_BARE expects rsp 8 mod 16 in %s (has 0)" % name,
                            "invoke REQUIRE_SELF_BARE before pushing, or use REQUIRE_SELF"))
            q.append((pc + 1, par))
            continue
        cm = re.match(r'^call\s+(\S+)', s)
        if cm:
            target = cm.group(1)
            if target not in preserve and target not in labels and par == 8 and ln not in reported:
                reported.add(ln)
                bad.append((path, ln,
                            "rsp misaligned (8 mod 16) at `%s` in bare function %s" % (s, name),
                            "push an odd number of registers or `sub rsp, 8` before the call"))
            q.append((pc + 1, par))
            continue
        if _BARE_ALIGNED_RE.match(s):
            if par == 8 and ln not in reported:
                reported.add(ln)
                bad.append((path, ln,
                            "rsp misaligned (8 mod 16) at `%s` in bare function %s" % (s, name),
                            "push an odd number of registers or `sub rsp, 8` before calling"))
            if s.startswith(('RAISE', 'FAIL')):
                continue
            # Branching call macros (e.g. NO_KEYWORDS_RET ..., .fail)
            ml = re.search(r'(\.\w+)\s*$', s)
            if ml and ml.group(1) in labels:
                q.append((labels[ml.group(1)], par))
            q.append((pc + 1, par))
            continue
        jm = _CFG_JMP_RE.match(s)
        if jm:
            if jm.group(1) in labels:
                q.append((labels[jm.group(1)], par))
            continue
        jcm = _CFG_JCC_RE.match(s)
        if jcm:
            if jcm.group(1) in labels:
                q.append((labels[jcm.group(1)], par))
            q.append((pc + 1, par))
            continue
        # Branching macros whose trailing argument is a local label (ERR_*, etc.)
        ml = re.search(r'(?:^|\s|,)(\.\w+)\s*$', s)
        if ml and ml.group(1) in labels:
            q.append((labels[ml.group(1)], par))
        q.append((pc + 1, par))
    return bad


def check_alignment(files):
    """In a call-entered function, rsp must be 16-byte aligned at every call.

    Framed functions (DEF_FUNC / DEF_FUNC_LOCAL) check `(frame + 8*pushes +
    extra sub rsp) % 16 == 0`.  Bare functions (DEF_FUNC_BARE /
    DEF_FUNC_BARE_LOCAL) walk the intra-function CFG across mid-body pushes,
    pops, and rsp adjustments.
    """
    handlers, handler_targets = _find_handler_targets()
    preserve = _find_preserve_helpers(files)
    bad = []
    for path in files:
        src = open(path).read()
        # Every plain `NAME equ <arithmetic>` in the file, so a prologue's own
        # `sub rsp, SOME_SIZE` can be evaluated below.
        consts = {}
        for cm in re.finditer(r'^(\w+)\s+equ\s+(.+?)\s*(?:;.*)?$', src, re.M):
            try:
                consts[cm.group(1)] = eval(cm.group(2), {"__builtins__": {}},
                                           dict(consts))
            except Exception:
                pass
        # Use [^\n]* (not .*) so a trailing comment under re.S cannot swallow
        # across lines to the next END_FUNC.
        for m in re.finditer(r'^(DEF_FUNC(?:_LOCAL)?)\s+(\w+)(?:\s*,\s*([^\s;]+))?[^\n]*$(.*?)^END_FUNC',
                             src, re.M | re.S):
            name, frame, body = m.group(2), m.group(3), m.group(4)
            if name in handlers:
                continue        # judged by check_handler_alignment instead
            if '%' in m.group(0).split('\n')[0]:
                continue        # inside a %macro: the name is a parameter, and
                                # its prologue may be conditional
            if not re.search(CALLS_RE, body, re.M):
                continue
            n = 0
            if frame:
                if frame.isdigit():
                    n = int(frame)
                else:
                    e = re.search(r'^%s\s+equ\s+(.+?)\s*(?:;.*)?$' % re.escape(frame), src, re.M)
                    if not e:
                        continue                    # defined elsewhere; skip
                    expr = e.group(1)
                    try:
                        n = eval(expr, {"__builtins__": {}}, {})   # plain arithmetic only
                    except Exception:
                        continue                    # symbolic (struct sizes); skip
            # Count pushes before the first non-push instruction.  A function
            # whose pushes are on a branch rather than in the prologue can say
            # so on its declaration; arena_alloc is the only one that needs to.
            ann = re.search(r';[^\n]*\blint:\s*pushes=(\d+)', m.group(0).split('\n')[0])
            if ann:
                p = int(ann.group(1))
            else:
                # Pushes and a `sub rsp` may come in either order -- a few
                # prologues carve their slots first -- so both are counted
                # until the first instruction that is neither.
                p = 0
                for line in body.strip().splitlines():
                    s = line.split(';')[0].strip()
                    if not s or s.startswith('%'):
                        continue        # a preprocessor directive, not code
                    if s.startswith('push '):
                        p += 1
                    elif re.match(r'^sub\s+rsp\s*,', s):
                        continue        # measured as `extra` below
                    else:
                        break
            # A prologue that carves its own space after the pushes counts
            # too, and a few do: pyc_read_file reserves a struct stat that way
            # and addresses it relative to rbp, so its DEF_FUNC frame is 0 and
            # its rsp is nonetheless aligned.  Growing the DEF_FUNC frame of
            # such a function is not the fix -- it moves rsp without moving
            # the rbp-relative buffer, which then overlaps the saved
            # registers.
            extra = 0
            for line in body.strip().splitlines():
                s = line.split(';')[0].strip()
                if not s or s.startswith('%'):
                    continue
                if s.startswith('push '):
                    continue        # already counted above
                sub = re.match(r'^sub\s+rsp\s*,\s*(.+)$', s)
                if not sub:
                    break
                try:
                    extra += eval(sub.group(1), {"__builtins__": {}},
                                  dict(consts))
                except Exception:
                    extra = None
                    break
            if extra is None:
                continue                # symbolic; not ours to judge
            if (n + 8 * p + extra) % 16:
                bad.append((path, 0,
                            "rsp misaligned at calls in %s (frame %d + %d pushes%s)"
                            % (name, n, p, " + sub rsp, %d" % extra if extra else ""),
                            "make the frame %d bytes"
                            % (n + (16 - (n + 8 * p + extra) % 16))))
        for m in re.finditer(r'^(DEF_FUNC_BARE(?:_LOCAL)?)\s+(\w+)([^\n]*)$(.*?)^END_FUNC',
                             src, re.M | re.S):
            name, hdr_rest, body = m.group(2), m.group(3), m.group(4)
            if '%' in hdr_rest or '%' in name:
                continue
            if 'lint: aligned-entry' in hdr_rest:
                continue
            if name in handlers or name in handler_targets or name in preserve:
                continue
            base_line = src[:m.start()].count('\n') + 1
            bad.extend(_check_bare_alignment(path, name, body, consts, preserve, base_line))
    return bad

REGS = frozenset(
    'rax rbx rcx rdx rsi rdi rbp rsp r8 r9 r10 r11 r12 r13 r14 r15 '
    'eax ebx ecx edx esi edi ebp esp r8d r9d r10d r11d r12d r13d r14d r15d '
    'ax bx cx dx si di al bl cl dl sil dil r8b r9b r10b r11b r12b r13b r14b r15b'
    .split())

def check_rel(files):
    """Every reference to a global symbol must be rip-relative.

    There is no `default rel`, so a bare `[symbol]` assembles as an absolute
    32-bit displacement.  It happens to link under -no-pie and is still wrong.
    The tree has thousands of `[rel ...]` and no absolute references; this
    keeps it that way.
    """
    bad = []
    pat = re.compile(r'\[\s*([a-zA-Z_][a-zA-Z0-9_.]*)\s*(?:[-+][^\]]*)?\]')
    # A usage string may well contain "[option]"; strings are not operands.
    lit = re.compile(r'"[^"]*"|\'[^\']*\'|`[^`]*`')
    for path in files:
        for n, line in enumerate(open(path), 1):
            code = lit.sub('', line).split(';')[0]
            if 'rel ' in code or code.lstrip().startswith('%'):
                continue
            for m in pat.finditer(code):
                sym = m.group(1)
                if sym in REGS or '.' in sym or sym.isdigit():
                    continue
                bad.append((path, n, "bare [%s] is an absolute reference" % sym,
                            "write [rel %s]" % sym))
    return bad

def check_exports(files):
    """A `global X` with no definition of X in the same file.

    NASM does not complain: it emits nothing at all for the symbol, so the
    export silently does not exist and every reader is told a name is available
    that is not.  These arise when a data label is deleted and its `global` is
    left behind -- four dunder-name strings in src/dunder.asm went that way.
    """
    bad = []
    for path in files:
        src = open(path).read()
        exported = [n.strip().split(':')[0]
                    for lst in re.findall(r'^\s*global\s+([^;\n]+)', src, re.M)
                    for n in lst.split(',') if n.strip()]
        exported = [n for n in exported if re.fullmatch(r'\w+', n)]
        if not exported:
            continue
        defined = set(re.findall(r'^(\w+):', src, re.M))
        defined |= set(re.findall(r'^DEF_FUNC(?:_BARE_LOCAL|_BARE|_LOCAL)?\s+(\w+)', src, re.M))
        defined |= set(re.findall(r'^(\w+)\s+equ\s', src, re.M))
        for g in sorted(set(exported) - defined):
            bad.append((path, 0, "global %s, but %s is never defined here" % (g, g),
                        "define it, or drop the export"))
    return bad

def check_frame_offsets(files):
    """A raw `[rbp - 8]` where a named frame constant belongs.

    A hand-picked offset silently overlaps the slot above it the first time a
    struct in the same frame grows, and the symptom is one field reading as
    garbage.  `rsp`-relative scratch is conventionally written raw and is not
    checked; it is `rbp` frames that must be named.
    """
    bad = []
    lit = re.compile(r'"[^"]*"|\'[^\']*\'|`[^`]*`')
    pat = re.compile(r'\[\s*rbp\s*[-+]\s*(?:0x[0-9a-fA-F]+|\d+)\s*\]')
    for path in files:
        for n, line in enumerate(open(path), 1):
            code = lit.sub('', line).split(';')[0]
            m = pat.search(code)
            if m:
                bad.append((path, n, "raw frame offset %s" % m.group(0),
                            "name it with an equ constant"))
    return bad

# Files whose contents a generator writes.  CLAUDE.md's size cap is about what
# a person has to read and edit, so these are exempt -- gen_unicodename.py's
# output is one table and nobody navigates it by hand.
GENERATED = {
    'src/compiler/tables.asm',
    'src/compiler/unicodename.asm',
    'src/compiler/unicodecase.asm',
    'src/compiler/prule.asm',
    'src/compiler/synerr_tables.asm',
    'src/modules/unicodedataprops.asm',
    'src/modules/unicodenorm_tables.asm',
    'src/modules/ucd32_tables.asm',
    'src/dtoa_tables.asm',
    'src/builtins/doc.asm',
    'src/stdlib_names.asm',
    'src/modules/frozen_tables.asm',
}

SIZE_CAP = 128 * 1024


def check_file_size(files):
    """No hand-written .asm over CLAUDE.md's cap.

    class.asm reached 116k holding the metatype, the instance, the bound
    method and the builtin-subclass constructors, and the cost was not
    aesthetic: nothing in it could be found without grep, and the seams
    between those four were invisible until someone went looking for them.
    """
    bad = []
    for path in files:
        if path in GENERATED:
            continue
        n = os.path.getsize(path)
        if n > SIZE_CAP:
            bad.append((path, 0,
                        "%d bytes, over the %dk cap for a hand-written file"
                        % (n, SIZE_CAP // 1024),
                        "split it along a seam it already has"))
    return bad


def check_slot_table(files):
    """Rows of slot_table that drive the same slot must be adjacent.

    type_install_slots resolves a slot from every dunder that names it -- both
    __setattr__ and __delattr__ drive tp_setattr, all six comparisons drive
    tp_richcompare, and each binary operator's forward and reflected names
    drive one nb_ field.  It walks the table once and flushes a slot when the
    NEXT row names a different one, which is CPython's own
    `do { ... } while ((++p)->offset == offset)`.

    Scattered rows silently undo each other: with __radd__ thirty rows after
    __add__, a class defining only __add__ had its wrapper installed by the
    first row and cleared by the second, and every builtin subclass lost its
    arithmetic.
    """
    bad = []
    for path in files:
        if not path.endswith('slots.asm'):
            continue
        with open(path) as fh:
            lines = fh.read().split('\n')
        try:
            start = next(i for i, l in enumerate(lines)
                         if l.startswith('slot_table:'))
        except StopIteration:
            continue
        seen = {}
        prev = None
        for n in range(start + 1, len(lines)):
            line = lines[n]
            if not line.startswith('    dq sl_'):
                if line.strip().startswith('dq 0'):
                    break
                continue
            parts = [x.strip() for x in line.replace('    dq ', '').split(',')]
            if len(parts) < 3:
                continue
            key = (parts[1], parts[2])
            if key != prev and key in seen:
                bad.append((path, n + 1,
                            "slot_table row for %s is not beside the other "
                            "rows that drive %s" % (parts[0], parts[2]),
                            "move it next to line %d" % (seen[key] + 1)))
            seen.setdefault(key, n)
            prev = key
    return bad


def docblock_debt(path):
    """(functions with no docblock, docblocks with no `->` signature line).

    A docblock is the heavy separator block immediately above the DEF_FUNC,
    reached past whatever frame-layout `equ` constants sit between the two --
    doc/asm-style.md puts them there on purpose, so they must not break the
    association.
    """
    lines = open(path).read().split('\n')
    nodoc = nosig = 0
    # A DEF_FUNC inside a %macro body defines whatever the invocation names,
    # and its documentation is the macro's own docblock -- which the walk below
    # cannot reach, because the `%macro` line stops it.  Skip those, the way
    # check_alignment already does.  bytearray_methods.asm's BA_SHARED and
    # methods/object.asm's DEF_DUNDER_* family are what this is about.
    in_macro = False
    for i, L in enumerate(lines):
        if re.match(r'^\s*%macro\s', L):
            in_macro = True
        elif re.match(r'^\s*%endmacro\b', L):
            in_macro = False
        if in_macro:
            continue
        if not re.match(r'^DEF_FUNC(?:_LOCAL|_BARE_LOCAL|_BARE)?\s+\w+', L):
            continue
        j = i - 1
        # Walk back over the frame-layout constants doc/asm-style.md puts between the
        # docblock and the DEF_FUNC, and over a single-semicolon comment on
        # one of them -- an `equ` that needs explaining is still part of the
        # layout block, not a docblock of its own.
        while j >= 0 and (re.match(r'^\w+\s+equ\s', lines[j])
                          or not lines[j].strip()
                          or re.match(r'^\s*;[^;]', lines[j])
                          or lines[j].strip() == ';'
                          or re.match(r'^\s*(?:extern|global|align)\s', lines[j])):
            j -= 1
        if j < 0 or not lines[j].startswith(';;'):
            nodoc += 1
            continue
        k = j
        while k >= 0 and lines[k].startswith(';;'):
            k -= 1
        if '->' not in '\n'.join(lines[k + 1:j + 1]):
            nosig += 1
    return nodoc, nosig


def check_docblocks(files):
    """Every hand-written function must have a `;;` docblock containing a `->`
    signature line (hard error, tree-wide).
    """
    bad = []
    for path in files:
        if path in GENERATED:
            continue
        nodoc, nosig = docblock_debt(path)
        n = nodoc + nosig
        if n:
            bad.append((path, 0,
                        "%d function(s) with no docblock or no `->` signature" % n,
                        "add a `;;` docblock with a `->` signature line"))
    return bad


def check_separators(files):
    """The heavy separator is `;; ` plus 76 `=`, exactly 79 columns.

    A single-semicolon rule reads as an ordinary inline comment, which makes it
    harder to see where one function's documentation ends and the next begins.
    The lighter `;; ---` divider some files use to label a section is a
    different thing and is left alone.
    """
    RULE = ';; ' + '=' * 76
    bad = []
    for path in files:
        for n, line in enumerate(open(path), 1):
            ln = line.rstrip('\n')
            if re.match(r'^; [-=]{20,}\s*$', ln):
                bad.append((path, n, "separator rule with a single `;`",
                            "use `;;`, and `=` for the heavy form"))
            elif re.match(r'^;; ={20,}\s*$', ln) and ln != RULE:
                bad.append((path, n, "heavy separator is %d columns" % len(ln),
                            "`;; ` and 76 `=`, 79 columns"))
    return bad

def check_markers(files):
    """Every function opens with DEF_FUNC* and closes with a matching END_FUNC.

    A `global f` plus a bare `f:` assembles and runs, but emits no ELF size, so
    GDB cannot find the function's boundaries -- and it blinds four of the
    checks here to the rest of the file, because they scan between the two
    markers.  Checking sequential 1:1 pairing also catches swapped END_FUNC
    names, which silently emit negative (wrapped 64-bit) ELF symbol sizes.
    """
    bad = []
    for path in files:
        cur = None
        in_macro = False
        for n, line in enumerate(open(path), 1):
            if re.match(r'^\s*%macro\b', line):
                in_macro = True
            elif re.match(r'^\s*%endmacro\b', line):
                in_macro = False
            if in_macro:
                continue
            m = re.match(r'^DEF_FUNC(?:_BARE_LOCAL|_BARE|_LOCAL)?\s+(\w+)', line)
            if m:
                if cur is not None:
                    bad.append((path, n,
                                "DEF_FUNC %s opened before END_FUNC %s (line %d)" % (m.group(1), cur[0], cur[1]),
                                "add END_FUNC %s" % cur[0]))
                cur = (m.group(1), n)
                continue
            m2 = re.match(r'^END_FUNC\s+(\w+)', line)
            if m2:
                if cur is None:
                    bad.append((path, n,
                                "END_FUNC %s with no DEF_FUNC" % m2.group(1),
                                "open it with DEF_FUNC_BARE, not `global` + a bare label"))
                elif cur[0] != m2.group(1):
                    bad.append((path, n,
                                "END_FUNC %s does not match DEF_FUNC %s (line %d)" % (m2.group(1), cur[0], cur[1]),
                                "close with END_FUNC %s" % cur[0]))
                    cur = None
                else:
                    cur = None
        if cur is not None:
            bad.append((path, cur[1],
                        "DEF_FUNC %s with no END_FUNC" % cur[0],
                        "add END_FUNC %s" % cur[0]))
    return bad

def check_text(files):
    """Two formatting rules that are free to keep and awkward to restore.

    Tabs make the column-32 comment convention unreproducible, and an indented
    DEF_FUNC/END_FUNC hides the function from every regex here.
    """
    bad = []
    for path in files:
        for n, line in enumerate(open(path), 1):
            if '\t' in line:
                bad.append((path, n, "tab character", "use spaces"))
            if re.match(r'\s+(DEF_FUNC|END_FUNC)\b', line):
                bad.append((path, n, "indented function marker",
                            "DEF_FUNC and END_FUNC sit at column 0"))
    return bad

def check_guards(paths):
    """Each .inc has an include guard named for the file, echoed on the %endif.

    Without one a second include redefines every struc, and NASM's error names
    the field rather than the file.
    """
    bad = []
    for path in paths:
        src = open(path).read()
        want = os.path.basename(path).replace('.', '_').upper()
        if not re.search(r'^%ifndef\s+' + want + r'\s*$', src, re.M):
            bad.append((path, 0, "no include guard named " + want,
                        "%ifndef {0} / %define {0}".format(want)))
        elif not re.search(r'^%endif\s*;\s*' + want + r'\s*$', src, re.M):
            bad.append((path, 0, "%endif does not echo " + want,
                        "write `%endif ; " + want + "`"))
    return bad

def type_field_count(headers):
    """How many qwords a PyTypeObject is, from the struct declaration."""
    for path in headers:
        m = re.search(r'struc\s+PyTypeObject(.*?)endstruc', open(path).read(), re.S)
        if m:
            body = m.group(1)
            nq = len(re.findall(r'^\s*\.\w+:\s*resq\s+1', body, re.M))
            nd = len(re.findall(r'^\s*\.\w+:\s*resd\s+1', body, re.M))
            if re.search(r'^\s*OB_HEAD\b', body, re.M):
                nq += 3  # 4 resd + 1 resq = 24 bytes = 3 qwords
            return nq + nd // 2
    return None

def check_type_tables(files, nfields):
    """A static type table must be the whole PyTypeObject.

    NASM has nothing to say about a table that stops early: the fields past
    the end read whatever the next object in the section happens to be.  Both
    tables that were short here used `times N dq 0` for their tail and were
    left behind when a field was added -- super_type read its tp_flags,
    tp_traverse and tp_dictoffset out of the type object that followed it.

    A structseq type carries one extra qword, its descriptor, one past the
    end; those are the only tables allowed to be longer.
    """
    if not nfields:
        return []
    dq = re.compile(r'^\s*dq\s')
    times = re.compile(r'^\s*times\s+(\d+)\s+dq\s')
    skip = re.compile(r'^\s*(?:extern|global)\s')
    label = re.compile(r'^([A-Za-z_][A-Za-z0-9_]*(?:_type|_metatype)):\s*(?:;.*)?$')
    bad = []
    for path in files:
        lines = open(path).read().split('\n')
        i = 0
        while i < len(lines):
            m = label.match(lines[i])
            if m:
                j, n, last = i + 1, 0, None
                while j < len(lines):
                    L = lines[j]
                    t = times.match(L)
                    if t:
                        n += int(t.group(1)); last = j; j += 1
                    elif dq.match(L):
                        n += 1; last = j; j += 1
                    elif skip.match(L):
                        j += 1
                    elif n and (L.strip().startswith(';') or not L.strip()):
                        k = j
                        while k < len(lines) and (lines[k].strip().startswith(';')
                                                  or not lines[k].strip()):
                            k += 1
                        if k < len(lines) and (dq.match(lines[k]) or times.match(lines[k])
                                               or skip.match(lines[k])):
                            j = k
                        else:
                            break
                    else:
                        break
                if n >= 20:
                    extra = 1 if 'STRUCTSEQ_DESC' in lines[last] else 0
                    if n != nfields + extra:
                        bad.append((path, i + 1,
                                    "type table %s has %d qwords, PyTypeObject is %d"
                                    % (m.group(1), n, nfields + extra),
                                    "a short table reads the next object's fields"))
            i += 1
    return bad

def check_macro_type_tables(files, nfields):
    """A type table emitted by a macro must match PyTypeObject's full width.

    A macro body is recognized as a type table when it lays out both
    ob_ref_local and tp_name.
    """
    if not nfields:
        return []
    dq = re.compile(r'^\s*(?:dq|times\s+(\d+)\s+dq)\s')
    bad = []
    for path in files:
        src = open(path).read()
        for m in re.finditer(r'^%macro\s+(\w+)\s+\d+(?:-\d+)?(?:\s+\S+)?\s*$(.*?)^%endmacro',
                             src, re.S | re.M):
            body = m.group(2)
            if 'ob_ref_local' not in body or 'tp_name' not in body:
                continue
            n = 0
            in_else = False
            for L in body.split('\n'):
                s = L.strip()
                if s.startswith('%else'):
                    in_else = True
                    continue
                if s.startswith('%endif'):
                    in_else = False
                    continue
                if in_else:
                    continue
                d = dq.match(L)
                if d:
                    n += int(d.group(1)) if d.group(1) else 1
            if n != nfields:
                line = src[:m.start()].count('\n') + 1
                bad.append((path, line,
                            "macro %s lays out %d qwords, PyTypeObject is %d"
                            % (m.group(1), n, nfields),
                            "every type it builds reads the next object's fields"))
    return bad


TP_FLAGS_PREPUB_FILES = frozenset({
    'src/buildclass/buildclass.asm',
    'src/buildclass/type.asm',
    'src/buildclass/ns.asm',
    'src/buildclass/stmt.asm',
    'src/pyo/structseq.asm',
    'src/modules/asyncio_future.asm',
    'src/modules/asyncio_task.asm',
})
TP_FLAGS_WRITE_RE = re.compile(
    r'^\s*(?!lock\b)(?:mov|or|and|xor|bts|btr)\b[^;\n]*\[[^\]\n]*PyTypeObject\.tp_flags\]',
    re.I,
)


def check_tp_flags_writes(files):
    """Post-publication writes to PyTypeObject.tp_flags must be atomic (`lock`)."""
    bad = []
    for path in files:
        if path in TP_FLAGS_PREPUB_FILES:
            continue
        for lineno, line in enumerate(open(path), 1):
            code = line.split(';', 1)[0]
            if 'PyTypeObject.tp_flags]' not in code:
                continue
            # Only flag when tp_flags is the destination operand (before comma).
            lhs = code.split(',', 1)[0]
            if TP_FLAGS_WRITE_RE.match(lhs):
                bad.append((path, lineno,
                            "unlocked write to PyTypeObject.tp_flags: `%s`" % code.strip(),
                            "use `lock or` / `lock cmpxchg` so concurrent weakref/slot updates cannot be lost"))
    return bad


def all_asm():
    """Every hand-written .asm in the tree."""
    return sorted(glob.glob('src/*.asm') + glob.glob('src/*/*.asm') + glob.glob('src/*/*/*.asm'))


def _file_consts(src):
    """Every plain `NAME equ <arithmetic>` in a file, evaluated in order.

    A prologue that carves `sub rsp, CFX_FRAME2 - 8` is as much a stack
    adjustment as `sub rsp, 128`, and reading only the literal form was one of
    the two holes that let a misaligned handler through.
    """
    consts = {}
    for cm in re.finditer(r'^(\w+)\s+equ\s+(.+?)\s*(?:;.*)?$', src, re.M):
        try:
            consts[cm.group(1)] = eval(cm.group(2), {"__builtins__": {}},
                                       dict(consts))
        except Exception:
            pass
    return consts


def _rsp_delta(line, consts):
    """(+bytes, ok) for one instruction's effect on rsp."""
    if line.startswith('push '):
        return 8, True
    if line.startswith('pop '):
        return -8, True
    mv = re.match(r'^(sub|add)\s+rsp\s*,\s*(.+)$', line)
    if not mv:
        return 0, True
    try:
        v = eval(mv.group(2), {"__builtins__": {}}, dict(consts))
    except Exception:
        return 0, False             # symbolic: the depth is no longer known
    return (v if mv.group(1) == 'sub' else -v), True


def _handler_walk(path, name, body, base, consts):
    """Depth-track a handler's body, resolving labels by their arrivals.

    Each label's depth is taken from the depths control can reach it at: the
    fall-through plus every jump that names it.  When all arrivals agree the
    walk resumes there; when they disagree or any is unknown, that label stays
    unknown and so does what follows it.  Runs up to three passes so forward
    jumps settle.
    """
    lines = [l.split(';')[0].strip() for l in body.splitlines()]
    lines = [l for l in lines if l and not l.startswith('%')]

    label_depths = {}
    for _ in range(3):
        arrivals = {}
        depth, known = base, True
        for line in lines:
            lm = re.match(r'^(\.?\w+):$', line)
            if lm:
                lab = lm.group(1)
                if known:
                    arrivals.setdefault(lab, set()).add(depth)
                if lab in label_depths:
                    depth, known = label_depths[lab], True
                else:
                    known = False
                continue
            jm = re.match(r'^j\w+\s+(\.?\w+)\s*$', line)
            if jm and known:
                arrivals.setdefault(jm.group(1), set()).add(depth)
            if re.match(r'^(jmp|ret)\b', line):
                known = False       # the fall-through is unreachable
                continue
            d, ok = _rsp_delta(line, consts)
            if not ok:
                known = False
            depth += d
        settled = {k: next(iter(v)) for k, v in arrivals.items() if len(v) == 1}
        if settled == label_depths:
            break
        label_depths = settled

    bad = []
    depth, known = base, True
    for line in lines:
        lm = re.match(r'^(\.?\w+):$', line)
        if lm:
            lab = lm.group(1)
            if lab in label_depths:
                depth, known = label_depths[lab], True
            else:
                known = False
            continue
        if re.match(r'^call\s', line) and known and depth % 16:
            bad.append(("%s %s %s" % (path, name, line),
                        "rsp misaligned at `%s` in handler %s (%d bytes below entry)"
                        % (line, name, depth)))
        if re.match(r'^(jmp|ret)\b', line):
            known = False
            continue
        d, ok = _rsp_delta(line, consts)
        if not ok:
            known = False
        depth += d
    return bad


def check_handler_alignment(files):
    """rsp alignment at `call` inside an opcode handler (hard error).

    A handler is reached by `jmp` from the dispatcher, not by `call`, so there
    is no return address and rsp is 16-byte ALIGNED on entry -- the opposite of
    an ordinary function.  A DEF_FUNC handler's own `push rbp` is an odd slot,
    so it needs FRAME + 8*pushes == 8 (mod 16); a DEF_FUNC_BARE handler needs
    0 (mod 16).

    Which functions are handlers is read from the dispatch table in eval.asm.
    """
    ev = open('src/eval.asm').read()
    handlers = set(re.findall(r'^\s*dq\s+(op_\w+)', ev, re.M))
    bad = []
    for path in files:
        src = open(path).read()
        consts = _file_consts(src)
        for m in re.finditer(
                r'^(DEF_FUNC_BARE|DEF_FUNC)(?:_LOCAL)?[ \t]+(\w+)[ \t]*(?:,[ \t]*(\w+))?'
                r'[^\n]*$(.*?)^END_FUNC', src, re.M | re.S):
            kind, name, frame, body = m.groups()
            if name not in handlers:
                continue
            base = 0
            if kind == 'DEF_FUNC':
                base = 8
                if frame:
                    if frame.isdigit():
                        base += int(frame)
                    elif frame in consts:
                        base += consts[frame]
                    else:
                        continue       # a frame size we cannot resolve
            bad += _handler_walk(path, name, body, base, consts)

    return [(key.split()[0], 0, msg,
             "a handler is entered ALIGNED, so DEF_FUNC wants "
             "FRAME + 8*pushes == 8 (mod 16) and DEF_FUNC_BARE "
             "wants 0; pad the odd push")
            for key, msg in bad]


UNWIND_FLOOR = os.path.join(ROOT, 'tests', 'unwind_floor.txt')

# What ends a straight-line run backwards from a RAISE.  Anything above one of
# these reaches the RAISE only by a jump, so it is a different path.
UNWIND_STOP = re.compile(r'^\s*(?:DISPATCH(?:_SKIP)?\b|ret\b|jmp\b|leave\b'
                         r'|RAISE\b|SET_EXC\b|END_FUNC\b)')
UNWIND_DECREF = re.compile(r'^\s*(?:call\s+obj_decref\b|X?DECREF_V(?:_VM|AL)?\b'
                           r'|DECREF_REG(?:_VM)?\b)')
UNWIND_PUBLISH = re.compile(r'\[r12\s*\+\s*PyFrame\.disp_sp\]\s*,\s*r13|^\s*PUBLISH_SP_VM\b')


def check_unwind_balance(files):
    """A handler that pops an operand and then RAISEs must not also release it.

    DISPATCH publishes r13 (into PyFrame.disp_sp) BEFORE the handler runs,
    and eval_exception_unwind restores r13 from it and XDECREF_Vs every slot down
    to the handler's depth.  So a VPOP only moves r13: the slot still holds the
    pointer, and the unwinder is what gives that reference back.  Two rules
    follow, and the tree uses both:

      A  pop, do not release, do not republish -- the unwinder does it
      B  pop, release (or hand the reference on), and republish r13 at once

    Mixing them is a double free.  op_delete_attr did: `del range(i).start`
    decref'd the object and then RAISEd without republishing, so the unwinder
    released the same slot again and the heap was corrupted -- with the crash
    landing later, in the collector or inside malloc.

    A text linter cannot prove which rule a site is following, so this is a
    RATCHET on the shape: a decref in the straight-line run that falls into a
    RAISE, inside a handler that pops.  Each site listed in the floor has been
    read and is releasing something the unwinder does NOT cover -- a name
    string, or an operand whose stack slot has since been overwritten by a
    push.  A new one has to be read the same way.  Re-record with
      python3 src/compiler/lint.py --record-unwind
    """
    bad = []
    for path in files:
        if not path.startswith('src/opcodes/'):
            continue
        src = open(path).read()
        for m in re.finditer(r'^(DEF_FUNC(?:_LOCAL|_BARE_LOCAL|_BARE)?)\s+(\w+)[^\n]*$(.*?)^END_FUNC',
                             src, re.M | re.S):
            name, body = m.group(2), m.group(3)
            if not re.search(r'^\s*VPOP', body, re.M):
                continue
            lines = body.split('\n')
            for i, L in enumerate(lines):
                if not re.match(r'^\s*RAISE\b', L):
                    continue
                # Walk back over the run that falls THROUGH into this RAISE.
                j = i - 1
                run = []
                while j >= 0 and not UNWIND_STOP.match(lines[j]):
                    run.append(lines[j])
                    j -= 1
                if any(UNWIND_PUBLISH.search(r) for r in run):
                    continue        # rule B, stated
                if not any(UNWIND_DECREF.match(r) for r in run):
                    continue        # rule A, and nothing released
                bad.append(("%s %s" % (path, name),
                            "%s releases a popped operand and then RAISEs"
                            % name))
    floor = set()
    try:
        for line in open(UNWIND_FLOOR):
            line = line.split('#')[0].strip()
            if line:
                floor.add(line)
    except FileNotFoundError:
        pass
    if '--record-unwind' in sys.argv:
        with open(UNWIND_FLOOR, 'w') as fh:
            fh.write("# Handlers that pop an operand, release something, and\n"
                     "# then RAISE without republishing r13 (PyFrame.disp_sp), one per\n"
                     "# line as `file handler`.  Every one listed here has been\n"
                     "# read: what it releases is NOT what the unwinder gives\n"
                     "# back.  A ratchet -- lint fails on any site not listed,\n"
                     "# so a new one has to be read too.  Re-record with\n"
                     "#   python3 src/compiler/lint.py --record-unwind\n")
            for key, _msg in sorted(set(bad)):
                fh.write(key + "\n")
        return []
    out = []
    seen = set()
    for key, msg in bad:
        if key in floor or key in seen:
            continue
        seen.add(key)
        out.append((key.split()[0], 0, msg,
                    "the unwinder releases the popped slot from "
                    "PyFrame.disp_sp; either drop the decref or republish r13"))
    return out


# --------------------------------------------------------------------------
# Encoding hygiene.
#
# None of these is a correctness rule -- every form they reject assembles to
# something that works.  They are here because the tree was swept clean of all
# four in one pass, and because each of them is the kind of thing that comes
# back one site at a time: `mov rdx, 0` reads perfectly well and costs five
# bytes more than `xor edx, edx` every time it is written.
#
# Where a shorter form would change the flags, the sweep left the long one
# alone, so a violation is not automatically a bug -- but it does have to be
# justified.  Say so in a trailing `; lint: flags` comment and the check will
# accept it.
# --------------------------------------------------------------------------
ENC_R64  = r'r(?:[a-d]x|[sd]i|bp|8|9|1[0-5])'
ENC_ANYR = (r'(?:r[a-d]x|r[sd]i|rbp|rsp|r8|r9|r1[0-5]|e[a-d]x|e[sd]i|ebp|esp'
            r'|r8d|r9d|r1[0-5]d|[a-d]x|si|di|r8w|r9w|r1[0-5]w'
            r'|[a-d]l|sil|dil|r8b|r9b|r1[0-5]b)')

def _enc_lines(path):
    """Code lines outside any data section, with their 1-based numbers."""
    out, in_text = [], True
    for n, raw in enumerate(open(path), 1):
        s = raw.split(';')[0].strip()
        m = re.match(r'^section\s+\.(\w+)', s)
        if m:
            in_text = m.group(1) == 'text'
            continue
        if in_text and s:
            out.append((n, s, raw))
    return out

def _check_null_after_ptr(path, lines, bad):
    """`V_TEST_PTR r, s` / `ja L` already sends NULL to L: 0 - 1 wraps above
    the pointer range.  A `test r, r` / `jz` AFTER it never branches: to the
    same label it is dead, and to another it is a NULL arm nothing reaches.

    A NULL test BEFORE it is left alone.  It is the cheaper test, and where
    NULL is the common answer -- a lookup that found nothing -- it is the
    fast path.
    """
    for k in range(len(lines) - 3):
        (_, a, _), (_, b, _), (n2, c, _), (_, d, _) = lines[k:k + 4]
        m = re.match(r'^V_TEST_PTR\s+(\S+)\s*,', a)
        j = re.match(r'^ja\s+(\S+)$', b)
        t = re.match(r'^test\s+(\S+)\s*,\s*(\S+)$', c)
        z = re.match(r'^(?:jz|je)\s+(\S+)$', d)
        if m and j and t and z and t.group(1) == t.group(2) == m.group(1):
            if z.group(1) == j.group(1):
                bad.append((path, n2, "NULL test after V_TEST_PTR %s is dead"
                            % m.group(1),
                            "delete it: `ja %s` already takes NULL" % j.group(1)))
            else:
                bad.append((path, n2, "NULL test after V_TEST_PTR %s never "
                            "branches: `ja %s` already took NULL"
                            % (m.group(1), j.group(1)),
                            "test for NULL before V_TEST_PTR"))
            continue


_JUMP_RE  = re.compile(r'^(jmp|j[a-z]+)\s+(?:short\s+|near\s+)?(\.?[\w.@$]+)$')
_LABEL_RE = re.compile(r'^(\.?[\w.@$]+):$')

def _check_jump_to_next(path, lines, bad):
    """A jump whose target is the next instruction does nothing.

    Only labels may sit between the jump and its target.  An unconditional
    one still costs a taken branch and ends the fetch block; a conditional
    one costs a predictor entry.  They are left behind when the code that
    used to follow is moved or deleted.
    """
    for k, (n, s, _) in enumerate(lines):
        m = _JUMP_RE.match(s)
        if not m:
            continue
        for _, t, _ in lines[k + 1:]:
            lab = _LABEL_RE.match(t)
            if not lab:
                break
            if lab.group(1) == m.group(2):
                bad.append((path, n, "`%s` jumps to the next instruction" % s,
                            "delete it"))
                break


def check_encoding(files):
    """Shorter-encoding rules, tree-wide.  See doc/asm-style.md."""
    bad = []
    for path in files:
        _check_null_after_ptr(path, _enc_lines(path), bad)
        _check_jump_to_next(path, _enc_lines(path), bad)
        for n, s, raw in _enc_lines(path):
            if 'lint: flags' in raw:
                continue
            m = re.match(r'^mov\s+(%s)\s*,\s*0$' % ENC_ANYR, s)
            if m:
                bad.append((path, n, "`%s` where xor would do" % s,
                            "xor the 32-bit form: it is 5 bytes shorter and "
                            "breaks the dependency on the old value"))
                continue
            m = re.match(r'^mov\s+(%s)\s*,\s*(0x[0-9a-fA-F]+|\d+)$' % ENC_R64, s)
            if m and 0 <= int(m.group(2), 0) <= 0x7fffffff:
                bad.append((path, n, "64-bit `%s` for a 32-bit immediate" % s,
                            "write the 32-bit register: it zero-extends, and "
                            "saves the REX.W and two immediate bytes"))
                continue
            m = re.match(r'^cmp\s+(%s)\s*,\s*0$' % ENC_ANYR, s)
            if m:
                bad.append((path, n, "`%s` where test would do" % s,
                            "test %s, %s -- identical flags, one byte shorter, "
                            "and it macro-fuses" % (m.group(1), m.group(1))))
                continue
            m = re.match(r'^and\s+(%s)\s*,\s*0x[fF]{8}$' % ENC_R64, s)
            if m:
                w = {'rax':'eax','rbx':'ebx','rcx':'ecx','rdx':'edx','rsi':'esi',
                     'rdi':'edi','rbp':'ebp'}.get(m.group(1), m.group(1) + 'd')
                bad.append((path, n, "`%s` is a zero-extend written the long way" % s,
                            "mov %s, %s" % (w, w)))
    return bad


def check_const_value(files):
    """A compile-time integer Value must be folded, not built at run time.

    `mov rdx, 0` / `V_PACK_I64 rdx, rcx` is about sixteen instructions to
    produce a constant the assembler can work out: an int immediate is just
    n + V_INT_BIAS.  V_INT(n) in include/value.inc does it for free.

    And it only works inside the immediate range.  V_INT is a `%define`, so
    NASM folds `V_INT(1 << 51)` into a FLOAT Value without a word -- the
    range is checked here instead, which is where the tree checks everything
    else the assembler will not.
    """
    bad = []
    vint = re.compile(r'V_INT\(\s*(-?(?:\d+|0x[0-9a-fA-F]+)(?:\s*<<\s*\d+)?)\s*\)')
    for path in files:
        for row in _enc_lines(path):
            n, line = row[0], row[1]
            for m in vint.finditer(line):
                try:
                    v = eval(m.group(1), {"__builtins__": {}}, {})
                except Exception:
                    continue
                if not -(1 << 50) <= v < (1 << 50):
                    bad.append((path, n,
                                "V_INT(%s) is outside the immediate range"
                                % m.group(1),
                                "NASM folds it into a float Value, silently;"
                                " box it at run time instead"))
    lit = re.compile(r'^mov\s+(\w+)\s*,\s*(-?\d+|0x[0-9a-fA-F]+)$')
    pack = re.compile(r'^V_PACK_I64\s+(\w+)\s*,')
    wide = lambda r: {'eax':'rax','ebx':'rbx','ecx':'rcx','edx':'rdx','esi':'rsi',
                      'edi':'rdi'}.get(r, r[:-1] if re.fullmatch(r'r\d+d', r) else r)
    for path in files:
        rows = _enc_lines(path)
        for i in range(len(rows) - 1):
            m1, m2 = lit.match(rows[i][1]), pack.match(rows[i + 1][1])
            if not (m1 and m2 and wide(m1.group(1)) == wide(m2.group(1))):
                continue
            # Only an immediate-range constant can be folded; a wider one
            # really does have to be boxed on the heap at run time.
            if not -(1 << 50) <= int(m1.group(2), 0) < (1 << 50):
                continue
            if True:
                bad.append((path, rows[i][0],
                            "V_PACK_I64 of the compile-time constant %s" % m1.group(2),
                            "mov %s, V_INT(%s) -- one instruction, folded by NASM"
                            % (wide(m1.group(1)), m1.group(2))))
    return bad


def _raise_map():
    import raisemap
    funcs, byfile, noret, may = raisemap.load()
    return raisemap, funcs, byfile


# What may record an exception inside src/compiler/: the builtin entry points
# (compile, exec, eval) and the driver that turns a recorded comp_error into
# a pending SyntaxError once every buffer is freed.  A pass does neither.
COMPILER_MAY_SET = ('src/compiler/compile.asm', 'src/compiler/comperr.asm')
COMPILER_SETTERS = frozenset(('SET_EXC', 'FAIL', 'set_exception',
                              'exc_install', 'NO_KEYWORDS_RET',
                              'NO_KEYWORDS_TP_INIT_RET'))
WALL_TOKEN = re.compile(r'[A-Za-z_][\w]*')
WALL_PUBLISH = frozenset(('PUBLISH_SP_VM', 'PUBLISH_FRAME'))


def check_raise_wall(files):
    """Only an opcode handler jumps into the unwinder.  A wall, not a ratchet.

    A jump-style raise abandons every native frame under it.  Inside a
    handler (src/opcodes/, src/eval.asm) that is the design: it IS the eval
    loop, and the unwinder releases what it left on the value stack.
    Anywhere else it leaks what those frames held and denies the caller the
    error, so everything that is CALLED records the exception and returns.
    The conversion finished; this keeps it finished.

    Outside the handler files, no line of code may NAME -- as a call, a
    branch target, an extern, an address taken, anything --

      - a function that never returns because it ends in the unwinder
        (raise_exception, raise_exception_obj, eval_exception_unwind, and
        whatever raisemap.py infers is built on them);
      - a macro whose body does, wherever it is defined: RAISE, and any macro in an .asm or .inc that expands to
        one of those or to a branch into the unwinder;
      - an ERR_*_JUMP, which is a handler's way of passing a callee's
        returned error on;
      - PUBLISH_SP_VM, which tells the unwinder what a HANDLER has
        left on the value stack and are a lie from anywhere else.

    Every line is read, inside a function or not and inside a %macro body or
    not: a DEF_FUNC a macro stamps out is invisible to raisemap's function
    map, and five RAISEs survived in exactly that shape (ucd32.asm) until
    this looked.  Comments and quoted text are not code.

    src/compiler/ is held to more: a pass cannot record an exception either
    -- `./apython foo.py` compiles before any frame exists, and the buffers
    a pass holds are freed by the driver -- so SET_EXC, FAIL, set_exception
    and exc_install appear only in compile.asm and comperr.asm.  A pass
    reports through comp_error.
    """
    import raisemap
    funcs, byfile, noret, may = raisemap.load()
    macros = raisemap.jumping_macros(noret, WALL_PUBLISH)
    bad = []
    for path in files:
        if raisemap.is_handler_file(path):
            continue
        in_compiler = (path.startswith('src/compiler/')
                       and path not in COMPILER_MAY_SET)
        for n, raw in enumerate(open(path, errors='replace'), 1):
            code = raisemap.strip(raw)
            if not code.strip():
                continue
            if re.match(r'^\s*%macro\s', code):
                continue            # the macro's NAME is not a use of it
            for tok in WALL_TOKEN.findall(code):
                if tok in noret:
                    bad.append((path, n,
                                "`%s` outside a handler" % tok,
                                "it ends in the unwinder: call its set_*"
                                " twin and go to the function's error exit"))
                elif tok in WALL_PUBLISH:
                    bad.append((path, n,
                                "`%s` outside a handler" % tok,
                                "only a handler knows what it has left on"
                                " the value stack; return the error and let"
                                " the handler publish"))
                elif tok in macros:
                    bad.append((path, n,
                                "`%s` outside a handler" % tok,
                                "the macro jumps into the unwinder: use"
                                " FAIL / SET_EXC / NO_KEYWORDS_RET, or check"
                                " a callee with ERR_NULL / ERR_M1 /"
                                " ERR_PENDING, and return the function's"
                                " `Fails:` value"))
                elif in_compiler and tok in COMPILER_SETTERS:
                    bad.append((path, n,
                                "`%s` in a compiler pass" % tok,
                                "a pass records its error with comp_error"
                                " and returns 0; only compile.asm and"
                                " comperr.asm make one pending"))
    return bad


def check_must_check(files):
    """A function that returns its errors must have them looked at.

    A missed check is not a crash: the caller carries on with a 0 it takes
    for an answer, and every gate stays green over it.  So the docblock's
    `Fails:` line is binding on every caller.
    """
    raisemap, funcs, byfile = _raise_map()
    return [(path, n,
             "`call %s` in %s is not checked" % (callee, caller),
             "%s returns its errors (`Fails:` in its docblock): follow the"
             " call with ERR_NULL / ERR_PENDING / ERR_M1, or say `err:` in a"
             " comment on the call line and why" % callee)
            for path, n, caller, callee in raisemap.unchecked_calls(funcs, byfile)]


SPLIT_VALUE_BANNED = re.compile(
    r'\b(V_PACK|V_UNPACK|V_PACK_INLINE|V_UNPACK_INLINE|V_PACK_CALL|'
    r'V_UNPACK_CALL|V_TAG_OF|VPUSH_VAL|VPOP_VAL|VPUSH_VAL_INLINE|'
    r'VPOP_VAL_INLINE|INCREF_VAL|DECREF_VAL|XDECREF_VAL|VALUE_FOR_TYPE|'
    r'RET_TAG_SMALLINT|SAVE_FAT_RESULT|RESTORE_FAT_RESULT|val_pack_cold|'
    r'val_unpack_cold|val_unpack|TAG_PTR|TAG_SMALLINT|TAG_FLOAT|TAG_NULL|'
    r'TAG_SLEEP|TAG_IO_WAIT|TAG_RC_BIT)\b'
)


def check_no_split_value(files, headers):
    """Forbid re-introducing deleted split-value (payload, tag) macros or TAG_*."""
    bad = []
    for path in list(files) + list(headers):
        for n, line in enumerate(open(path), 1):
            code = line.split(';', 1)[0]
            m = SPLIT_VALUE_BANNED.search(code)
            if m:
                bad.append((path, n,
                            "legacy split-value symbol `%s`" % m.group(1),
                            "the split (payload, tag) ABI has been removed; "
                            "use native 64-bit Value macros (value.inc)"))
    return bad


VM_TS_MACROS = re.compile(
    r'\b(INCREF_V_VM|DECREF_V_VM|XDECREF_V_VM|DECREF_V_LEAF|'
    r'INCREF_OBJ_VM|INCREF_VM|DECREF_VM|DECREF_REG_VM|'
    r'DECREF_OBJ_VM|DECREF_OBJ_LEAF|'
    r'CLEAR_ATTR_ERROR_PENDING_VM|PUBLISH_SP_VM|LOAD_CO_NAMES)\b'
)

R15_WRITE = re.compile(
    r'^\s*(?:(?:mov|lea|add|sub|xor|or|and|inc|dec|movzx|movsxd|imul|'
    r'shl|shr|sar|pop|not|neg|xchg|cmov\w+|VPOP|VPEEK|DUNDER_EXC_SAVE)\s+'
    r'r15[dwb]?\b|'
    r'(?:VPUSH_INT|VPUSH_FLOAT|INCREF_V(?:_VM)?|DECREF_V(?:_VM|_LEAF)?|'
    r'XDECREF_V(?:_VM|_LEAF)?|INCREF_OBJ(?:_VM)?|DECREF_OBJ(?:_VM|_LEAF)?|'
    r'INIT_OBJ_RC_S|V_IS_INT|V_IS_FLOAT|'
    r'V_TEST_PTR|V_FROM_F64|V_FROM_F64_TMP|V_FROM_I64|V_PACK_I64)\s+[^,\n]+,\s*r15[dwb]?\b)'
)


def check_handler_vm_regs(files):
    """Enforce the pinned r15 = ThreadState* VM register invariant.

    1. No opcode handler (nor eval_inline_resume / eval_hook_thunk) may write
       r15, which holds ThreadState* across the entire eval loop.
    2. No non-VM function may invoke handler-only *_VM / LOAD_CO_NAMES macros
       or dereference [r15 + ThreadState.*] unless it loaded r15 from
       [gs:ThreadState.ts_self] itself.
    """
    ev = open('src/eval.asm').read()
    handlers = set(re.findall(r'^\s*dq\s+(op_\w+)', ev, re.M))
    vm_handlers = handlers | {'eval_inline_resume', 'eval_hook_thunk',
                              'eval_frame_inline'}
    vm_all = vm_handlers | {'eval_frame', 'eval_dispatch', 'eval_return',
                            'eval_exception_unwind'}
    bad = []
    for path in files:
        src = open(path).read()
        for m in re.finditer(
                r'^(DEF_FUNC(?:_LOCAL|_BARE_LOCAL|_BARE)?)\s+(\w+)([^\n]*)$(?:(.*?)^END_FUNC)',
                src, re.M | re.S):
            name, body = m.group(2), m.group(4)
            start_line = src[:m.start()].count('\n') + 1
            body_lines = body.splitlines()
            if name in vm_handlers:
                for idx, raw in enumerate(body_lines):
                    code = raw.split(';', 1)[0]
                    if R15_WRITE.match(code):
                        bad.append((path, start_line + idx,
                                    "handler %s clobbers pinned r15 (ThreadState*)" % name,
                                    code.strip()))
                        break
            if name not in vm_all:
                stripped = "\n".join(l.split(';', 1)[0] for l in body_lines)
                loads_ts = bool(re.search(
                    r'^\s*mov\s+r15\s*,\s*\[gs:ThreadState\.ts_self\]',
                    stripped, re.M))
                sets_r15 = bool(re.search(
                    r'^\s*(?:mov|lea)\s+r15\s*,', stripped, re.M))
                for idx, raw in enumerate(body_lines):
                    code = raw.split(';', 1)[0]
                    mm = VM_TS_MACROS.search(code)
                    if mm and not loads_ts:
                        bad.append((path, start_line + idx,
                                    "non-handler %s uses VM-only macro `%s`"
                                    % (name, mm.group(1)),
                                    "r15 is only guaranteed to hold ThreadState* "
                                    "inside opcode handlers and eval loop routines"))
                        break
                    if (not sets_r15 and
                            re.search(r'\[r15\s*\+\s*ThreadState\.', code)):
                        bad.append((path, start_line + idx,
                                    "non-handler %s reads [r15 + ThreadState.*] "
                                    "without setting r15" % name,
                                    code.strip()))
                        break
    return bad


LAZY_NEEDS_PUB = re.compile(
    r'\b(?:call|RAISE|raise_exception|eval_exception_unwind|'
    r'ERR_NULL_JUMP|ERR_M1_JUMP|ERR_PENDING_JUMP|'
    r'DECREF_V_VM|XDECREF_V_VM|DECREF_REG_VM|DECREF_OBJ_VM|DECREF_VM)\b'
)
LAZY_PUB = re.compile(r'\b(?:PUBLISH_FRAME|CHECK_EVAL_SIGNALS)\b')
LAZY_LEAF_OK = frozenset(('op_interpreter_exit',))


def check_lazy_publish(files):
    """Enforce lazy frame state publication (#5).

    1. DISPATCH in src/include/macros.inc must not write PyFrame.disp_ip/disp_sp.
    2. eval_hook_thunk and every opcode_table handler that invokes a call,
       RAISE, ERR_*_JUMP, or eval_exception_unwind must publish frame state
       (PUBLISH_FRAME or CHECK_EVAL_SIGNALS) before doing so.
    """
    bad = []
    # 1. Verify DISPATCH stays free of disp_ip/disp_sp stores.
    macros_src = open('src/include/macros.inc').read()
    md = re.search(r'^%macro\s+_DISPATCH_AT\s+1\b(.*?)^%endmacro',
                   macros_src, re.M | re.S)
    if md:
        for idx, raw in enumerate(md.group(1).splitlines(), 1):
            code = raw.split(';', 1)[0]
            if 'PyFrame.disp_ip' in code or 'PyFrame.disp_sp' in code:
                bad.append(('src/include/macros.inc', 0,
                            "DISPATCH writes PyFrame.disp_ip/disp_sp",
                            "lazy publication (#5): remove eager frame stores "
                            "from DISPATCH and use PUBLISH_FRAME on non-leaf paths"))
                break

    # 2. Verify eval_hook_thunk and every non-leaf opcode_table(_s1) handler publish.
    ev = open('src/eval.asm').read()
    handlers = {'eval_hook_thunk'}
    for tbl in ('opcode_table', 'opcode_table_s1'):
        tm = re.search(r'^%s:(.*?)(?:\n\S|\Z)' % tbl, ev, re.M | re.S)
        if tm:
            handlers |= set(re.findall(r'dq\s+(op_\w+)', tm.group(1)))
    for path in files:
        src = open(path).read()
        for m in re.finditer(
                r'^(DEF_FUNC(?:_LOCAL|_BARE_LOCAL|_BARE)?)\s+(\w+)([^\n]*)$(?:(.*?)^END_FUNC)',
                src, re.M | re.S):
            name, body = m.group(2), m.group(4)
            if name not in handlers or name in LAZY_LEAF_OK:
                continue
            start_line = src[:m.start()].count('\n') + 1
            seen_pub = False
            for idx, raw in enumerate(body.splitlines()):
                code = raw.split(';', 1)[0]
                if LAZY_PUB.search(code):
                    seen_pub = True
                    break
                if LAZY_NEEDS_PUB.search(code):
                    bad.append((path, start_line + idx,
                                "handler %s calls/raises without prior PUBLISH_FRAME" % name,
                                "add PUBLISH_FRAME at handler entry or on the slow path "
                                "before any VPOP/call/RAISE: %s" % code.strip()))
                    break
    return bad


# Canonical 64-bit GPR names for ABI contract verification.
_REG64 = {}
for _r, _aliases in (
    ('rax', ('rax', 'eax', 'ax', 'al', 'ah')),
    ('rcx', ('rcx', 'ecx', 'cx', 'cl', 'ch')),
    ('rdx', ('rdx', 'edx', 'dx', 'dl', 'dh')),
    ('rbx', ('rbx', 'ebx', 'bx', 'bl', 'bh')),
    ('rsi', ('rsi', 'esi', 'si', 'sil')),
    ('rdi', ('rdi', 'edi', 'di', 'dil')),
    ('rbp', ('rbp', 'ebp', 'bp', 'bpl')),
    ('rsp', ('rsp', 'esp', 'sp', 'spl')),
    ('r8',  ('r8',  'r8d',  'r8w',  'r8b')),
    ('r9',  ('r9',  'r9d',  'r9w',  'r9b')),
    ('r10', ('r10', 'r10d', 'r10w', 'r10b')),
    ('r11', ('r11', 'r11d', 'r11w', 'r11b')),
    ('r12', ('r12', 'r12d', 'r12w', 'r12b')),
    ('r13', ('r13', 'r13d', 'r13w', 'r13b')),
    ('r14', ('r14', 'r14d', 'r14w', 'r14b')),
    ('r15', ('r15', 'r15d', 'r15w', 'r15b')),
):
    for _a in _aliases:
        _REG64[_a] = _r

SYSV_CALLER_SAVED = frozenset(('rax', 'rcx', 'rdx', 'rsi', 'rdi', 'r8', 'r9', 'r10', 'r11'))
LEAF_PRESERVE_MACROS = frozenset(('OBJ_LOCK', 'OBJ_UNLOCK', 'OBJ_LOCK2', 'OBJ_UNLOCK2',
                                  'RT_LOCK', 'RT_UNLOCK', 'RT_LOCK_GATED', 'RT_UNLOCK_GATED',
                                  'IC_READ_LOCK_VM', 'IC_READ_UNLOCK_VM'))

_WRITE_DST_RE = re.compile(
    r'^(?:lock\s+)?(?:mov|movzx|movsx|movsxd|lea|add|sub|xor|or|and|inc|dec|'
    r'not|neg|shl|shr|sar|sal|rol|ror|imul|cmov\w+|set\w+|bsf|bsr|pop|bswap|'
    r'INCREF_OBJ(?:_VM)?|V_FROM_I64|V_TO_I64|V_FROM_F64(?:_TMP)?|V_TO_F64|V_IS_INT|'
    r'V_IS_FLOAT|V_TEST_PTR|RET_NULL|RET_NONE|RET_TRUE|RET_FALSE)\b\s*(.*)$'
)


def _docblock_above(lines, func_idx):
    j = func_idx - 1
    while j >= 0:
        s = lines[j].strip()
        if not s or s.startswith('global ') or s.startswith('extern ') \
                or s.startswith('align ') or re.match(r'^\w+\s+equ\b', s) \
                or (s.startswith(';') and not s.startswith(';;')):
            j -= 1
            continue
        break
    if j < 0 or not lines[j].startswith(';;'):
        return []
    k = j
    while k >= 0 and lines[k].startswith(';;'):
        k -= 1
    return lines[k + 1:j + 1]


def _written_gprs(body, preserve_syms):
    """Return (written_regs, called_non_preserve, tail_non_preserve)."""
    written = set()
    called_non_preserve = []
    tail_non_preserve = []
    local_labels = set(re.findall(r'^(\.?\w+):', body, re.M))

    for raw in body.splitlines():
        code = raw.split(';', 1)[0].strip()
        if not code or code.endswith(':'):
            continue
        op = code.split()[0]
        if op == 'syscall':
            written |= {'rax', 'rcx', 'r11'}
            continue
        if op in ('cdq', 'cqo'):
            written.add('rdx')
            continue
        if op in ('mul', 'div', 'idiv'):
            written |= {'rax', 'rdx'}
            continue
        if op == 'lock':
            rest = code[4:].strip()
            if rest.startswith('cmpxchg'):
                written.add('rax')
            continue
        if op == 'cmpxchg':
            written.add('rax')
            continue
        if op in ('xchg', 'xadd'):
            ops = [o.strip() for o in code[len(op):].split(',')]
            for o in ops:
                r = _REG64.get(o)
                if r:
                    written.add(r)
            continue
        if op in ('RET_NULL', 'RET_NONE', 'RET_TRUE', 'RET_FALSE'):
            written.add('rax')
            continue
        if op == 'RET_BOOL_RAX':
            written |= {'rax', 'rdx'}
            continue
        if op in ('INCREF_V', 'INCREF_V_VM', 'INCREF_OBJ', 'INCREF_OBJ_VM'):
            ops = [o.strip() for o in code[len(op):].split(',')]
            if len(ops) >= 2 and ops[1] in _REG64:
                written.add(_REG64[ops[1]])
            continue
        if op == 'call':
            tgt = code.split()[1]
            if tgt not in local_labels and tgt not in preserve_syms:
                called_non_preserve.append(tgt)
            continue
        if op in CALL_MACROS:
            if op not in LEAF_PRESERVE_MACROS:
                called_non_preserve.append(op)
            continue
        if op == 'jmp':
            tgt = code.split()[1]
            if tgt not in local_labels and not tgt.startswith('[') and tgt not in preserve_syms:
                tail_non_preserve.append(tgt)
            continue
        m = _WRITE_DST_RE.match(code)
        if m:
            rest = m.group(1)
            if rest:
                dst = rest.split(',', 1)[0].strip()
                r = _REG64.get(dst)
                if r:
                    written.add(r)
                # Two-operand macros whose 2nd arg is scratch (V_IS_INT, V_TEST_PTR, V_FROM_I64, V_FROM_F64)
                if op in ('V_IS_INT', 'V_IS_FLOAT', 'V_TEST_PTR', 'V_FROM_I64', 'V_FROM_F64', 'V_FROM_F64_TMP'):
                    parts = [p.strip() for p in rest.split(',')]
                    if len(parts) >= 2 and parts[1] in _REG64:
                        written.add(_REG64[parts[1]])
                    if op in ('V_IS_INT', 'V_IS_FLOAT', 'V_TEST_PTR') and r:
                        written.discard(r)
    return written, called_non_preserve, tail_non_preserve


def check_abi_contracts(files):
    """Verify documented `;; ABI: leaf` and `;; ABI: preserve` contracts.

    - `;; ABI: leaf`: must be DEF_FUNC_BARE, touch no callee-saved register,
      and make no non-preserve calls (cold tail `jmp` is allowed unless
      `;; Clobbers:` is explicitly declared).  If `;; Clobbers:` is declared,
      every written GPR must appear in it.
    - `;; ABI: preserve`: every written GPR not listed in `;; Clobbers:`
      (default `none`) must be saved and restored via push/pop, and any call
      to a non-preserve callee requires saving all non-clobbered SysV
      caller-saved registers.
    """
    # Pass 1: discover all `;; ABI:`-annotated functions and their metadata.
    parsed = []
    preserve_syms = set()
    for path in files:
        src = open(path).read()
        if 'ABI:' not in src:
            continue
        lines = src.splitlines()
        for m in re.finditer(r'^(DEF_FUNC(?:_LOCAL|_BARE_LOCAL|_BARE)?)\s+(\w+)([^\n]*)$(?:(.*?)^END_FUNC)',
                             src, re.M | re.S):
            form, name, body = m.group(1), m.group(2), m.group(4)
            func_line = src[:m.start()].count('\n')
            doc = _docblock_above(lines, func_line)
            abi = None
            clobbers = None
            for dl in doc:
                am = re.match(r'^;;\s*ABI:\s*(\S+)', dl)
                if am:
                    abi = am.group(1)
                cm = re.match(r'^;;\s*Clobbers:\s*(.+)$', dl)
                if cm:
                    clobbers = cm.group(1).strip()
            if abi is not None:
                parsed.append((path, func_line + 1, form, name, body, abi, clobbers))
                if abi == 'preserve':
                    preserve_syms.add(name)

    bad = []
    for path, lineno, form, name, body, abi, clobbers_raw in parsed:
        if abi not in ('leaf', 'preserve'):
            bad.append((path, lineno,
                        "%s has invalid or missing `;; ABI:` (%r)" % (name, abi),
                        "use `;; ABI: leaf` or `;; ABI: preserve`"))
            continue

        clobbers = None
        if clobbers_raw is not None:
            if clobbers_raw.lower() == 'none':
                clobbers = set()
            else:
                clobbers = set()
                unknown = []
                for tok in re.split(r'[,\s]+', clobbers_raw):
                    if not tok or tok.lower() == 'flags':
                        continue
                    r = _REG64.get(tok.lower())
                    if r:
                        clobbers.add(r)
                    else:
                        unknown.append(tok)
                if unknown:
                    bad.append((path, lineno,
                                "%s has unknown Clobbers register(s): %s"
                                % (name, ", ".join(unknown)),
                                "list canonical 64-bit GPRs (e.g. rax, rdx) or `none`"))
                    continue

        written, called_non_pres, tail_non_pres = _written_gprs(body, preserve_syms)
        written.discard('rsp')

        if abi == 'leaf':
            if form not in ('DEF_FUNC_BARE', 'DEF_FUNC_BARE_LOCAL'):
                bad.append((path, lineno,
                            "ABI: leaf function %s must use DEF_FUNC_BARE" % name,
                            "found %s" % form))
            cs_written = sorted(written & (set(CALLEE_SAVED) | {'rbp'}))
            if cs_written:
                bad.append((path, lineno,
                            "ABI: leaf function %s writes callee-saved %s"
                            % (name, ", ".join(cs_written)),
                            "move slow work to a cold helper"))
            if called_non_pres:
                bad.append((path, lineno,
                            "ABI: leaf function %s calls non-preserve %s"
                            % (name, ", ".join(sorted(set(called_non_pres)))),
                            "use a cold tail jump or remove ABI: leaf"))
            if clobbers is not None:
                if tail_non_pres:
                    bad.append((path, lineno,
                                "ABI: leaf %s declares Clobbers but tail-jumps to %s"
                                % (name, ", ".join(sorted(set(tail_non_pres)))),
                                "drop Clobbers or tail-jump only to ABI: preserve"))
                extra = sorted(written - clobbers)
                if extra:
                    bad.append((path, lineno,
                                "ABI: leaf %s writes undeclared register(s) %s"
                                % (name, ", ".join(extra)),
                                "declared Clobbers: %s" % (clobbers_raw or "none")))
        else:
            # ABI: preserve
            allowed = clobbers if clobbers is not None else set()
            stripped = "\n".join(l.split(';', 1)[0] for l in body.splitlines())
            pushed = set(re.findall(r'^\s*push\s+(\w+)\s*$', stripped, re.M))
            popped = set(re.findall(r'^\s*pop\s+(\w+)\s*$', stripped, re.M))
            saved = {_REG64[r] for r in (pushed & popped) if r in _REG64}
            if form not in ('DEF_FUNC_BARE', 'DEF_FUNC_BARE_LOCAL'):
                saved.add('rbp')
            # Every written register must be saved/restored or in Clobbers.
            unpreserved = sorted(written - saved - allowed)
            if unpreserved:
                bad.append((path, lineno,
                            "ABI: preserve %s modifies unpreserved register(s) %s"
                            % (name, ", ".join(unpreserved)),
                            "push/pop them or list them in `;; Clobbers:`"))
            # Any call to a non-preserve helper clobbers SysV caller-saved regs.
            if called_non_pres or tail_non_pres:
                miss = sorted(SYSV_CALLER_SAVED - saved - allowed)
                if miss:
                    bad.append((path, lineno,
                                "ABI: preserve %s calls/jumps to %s without saving %s"
                                % (name, ", ".join(sorted(set(called_non_pres + tail_non_pres))),
                                   ", ".join(miss)),
                                "save all non-clobbered caller-saved GPRs"))
    return bad


GMP_READONLY_FUNCS = frozenset((
    '__gmpz_cmp', '__gmpz_cmp_si', '__gmpz_cmp_ui',
    '__gmpz_cmpabs', '__gmpz_cmpabs_ui',
    '__gmpz_sizeinbase', '__gmpz_fits_slong_p', '__gmpz_fits_ulong_p',
    '__gmpz_fits_sint_p', '__gmpz_fits_uint_p',
    '__gmpz_get_si', '__gmpz_get_ui', '__gmpz_get_d', '__gmpz_get_d_2exp',
    '__gmpz_get_str', '__gmpz_getlimbn',
    '__gmpz_tstbit', '__gmpz_popcount', '__gmpz_scan0', '__gmpz_scan1',
    '__gmpz_size', '__gmpz_sgn', '__gmpz_odd_p', '__gmpz_even_p',
    '__gmpz_export', '__gmpz_clear',
))
GMP_TWO_DEST_FUNCS = frozenset((
    '__gmpz_tdiv_qr', '__gmpz_fdiv_qr', '__gmpz_cdiv_qr',
    '__gmpz_tdiv_qr_ui', '__gmpz_fdiv_qr_ui', '__gmpz_cdiv_qr_ui',
    '__gmpz_sqrtrem', '__gmpz_rootrem', '__gmpz_swap',
))
GMP_THREE_DEST_FUNCS = frozenset((
    '__gmpz_gcdext',
))
GMP_FRESH_CTORS = re.compile(r'\bcall\s+(?:int_new_gmp|math_new_mpz)\b')
GMP_RAW_CTORS = re.compile(r'\bcall\s+(?:ap_malloc|int_alloc_raw)\b')
GMP_LEA_MPZ = re.compile(r'^\s*lea\s+(\w+)\s*,\s*\[\s*(\w+)\s*\+\s*PyIntObject\.mpz\s*\]')
GMP_ADD_MPZ = re.compile(r'^\s*add\s+(\w+)\s*,\s*PyIntObject\.mpz\b')
GMP_MOV_RR = re.compile(r'^\s*mov\s+(\w+)\s*,\s*(\w+)\s*$')
GMP_STORE_SLOT = re.compile(r'^\s*mov\s+(?:qword\s+)?\[\s*rbp\s*-\s*(\w+)\s*\]\s*,\s*(\w+)\s*$')
GMP_LOAD_SLOT = re.compile(r'^\s*mov\s+(\w+)\s*,\s*(?:qword\s+)?\[\s*rbp\s*-\s*(\w+)\s*\]\s*$')
GMP_PUSH_R = re.compile(r'^\s*push\s+(\w+)\s*$')
GMP_POP_R = re.compile(r'^\s*pop\s+(\w+)\s*$')
GMP_LOAD_RSP = re.compile(r'^\s*mov\s+(\w+)\s*,\s*(?:qword\s+)?\[\s*rsp\s*\]\s*$')
GMP_WRITE_REG = re.compile(
    r'^\s*(?:mov(?:zx|sx|sxd)?|lea|xor|add|sub|and|or|inc|dec|neg|not|shl|shr|sar|pop|imul)\s+(\w+)\b'
)


def check_gmp_immutability(files):
    """Ensure published PyIntObjects (alloc == 0 inline limbs) are never passed
    to a mutating __gmpz_* function as a destination.

    Tracks per-register and per-frame-slot provenance of fresh GMP-writable
    PyIntObjects (returned by int_new_gmp / math_new_mpz, or raw blocks from
    ap_malloc / int_alloc_raw initialized via __gmpz_init).  Any mutating
    __gmpz_* call whose destination operand (rdi; plus rsi/rdx for
    multi-output functions) derives from [base + PyIntObject.mpz] requires
    `base` to hold a fresh GMP-writable object, never a borrowed operand.
    """
    bad = []
    def_re = re.compile(r'^DEF_FUNC(?:_LOCAL|_BARE_LOCAL|_BARE)?\s+(\w+)')
    end_re = re.compile(r'^END_FUNC\b')
    call_re = re.compile(r'\b(?:call|jmp)\s+(__gmpz_\w+)\b')
    any_call_re = re.compile(r'\bcall\b')
    caller_saved = set(SYSV_CALLER_SAVED)

    for path in files:
        src = open(path).read()
        if '__gmpz_' not in src:
            continue
        lines = src.splitlines()
        cur_name = None
        cur_start = 0
        body_lines = []
        for lineno, raw in enumerate(lines, 1):
            dm = def_re.match(raw)
            if dm:
                cur_name = dm.group(1)
                cur_start = lineno
                body_lines = []
                continue
            if cur_name is not None:
                if end_re.match(raw):
                    fresh_regs = set()
                    raw_regs = set()
                    fresh_slots = set()
                    raw_slots = set()
                    # reg -> (base_reg, is_fresh, is_raw)
                    mpz_src = {}
                    # track which stack/frame slots last stored which reg
                    slot_src_reg = {}

                    for idx, bl in enumerate(body_lines):
                        code = bl.split(';', 1)[0].strip()
                        if not code:
                            continue

                        # 1. GMP calls / tail-jumps
                        cm = call_re.search(code)
                        if cm:
                            fn = cm.group(1)
                            if fn == '__gmpz_init':
                                info = mpz_src.get('rdi')
                                if info is not None:
                                    base, is_fresh, is_raw = info
                                    if not (is_fresh or is_raw):
                                        bad.append((
                                            path, cur_start + 1 + idx,
                                            "__gmpz_init writes rdi=PyIntObject.mpz "
                                            "(base %s) in %s without a raw/fresh allocation"
                                            % (base, cur_name),
                                            "published PyIntObjects have alloc==0 inline "
                                            "limbs; initialize only freshly allocated blocks"))
                                    else:
                                        fresh_regs.add(base)
                                        raw_regs.discard(base)
                                        for sl, sr in list(slot_src_reg.items()):
                                            if sr == base and sl in raw_slots:
                                                fresh_slots.add(sl)
                                                raw_slots.discard(sl)
                            elif fn not in GMP_READONLY_FUNCS:
                                if fn in GMP_THREE_DEST_FUNCS:
                                    dest_regs = ('rdi', 'rsi', 'rdx')
                                elif fn in GMP_TWO_DEST_FUNCS:
                                    dest_regs = ('rdi', 'rsi')
                                else:
                                    dest_regs = ('rdi',)
                                for reg in dest_regs:
                                    info = mpz_src.get(reg)
                                    if info is not None:
                                        base, is_fresh, _ = info
                                        if not is_fresh:
                                            bad.append((
                                                path, cur_start + 1 + idx,
                                                "mutating %s writes %s=PyIntObject.mpz "
                                                "(base %s) in %s on a non-fresh integer"
                                                % (fn, reg, base, cur_name),
                                                "published PyIntObjects have alloc==0 inline "
                                                "limbs; write only to a fresh int_new_gmp, "
                                                "math_new_mpz, or __gmpz_init'd block"))
                            fresh_regs -= caller_saved
                            raw_regs -= caller_saved
                            for r in caller_saved:
                                mpz_src.pop(r, None)
                            continue

                        # 2. Fresh / raw integer constructors and other calls
                        if GMP_FRESH_CTORS.search(code):
                            fresh_regs -= caller_saved
                            raw_regs -= caller_saved
                            for r in caller_saved:
                                mpz_src.pop(r, None)
                            fresh_regs.add('rax')
                            continue
                        if GMP_RAW_CTORS.search(code):
                            fresh_regs -= caller_saved
                            raw_regs -= caller_saved
                            for r in caller_saved:
                                mpz_src.pop(r, None)
                            raw_regs.add('rax')
                            continue
                        if any_call_re.search(code):
                            fresh_regs -= caller_saved
                            raw_regs -= caller_saved
                            for r in caller_saved:
                                mpz_src.pop(r, None)
                            continue

                        # 3. Taking &obj->mpz into a register
                        lm = GMP_LEA_MPZ.match(code)
                        if lm:
                            dst = _REG64.get(lm.group(1).lower())
                            base = _REG64.get(lm.group(2).lower())
                            if dst and base:
                                mpz_src[dst] = (base, base in fresh_regs, base in raw_regs)
                                fresh_regs.discard(dst)
                                raw_regs.discard(dst)
                            continue
                        am = GMP_ADD_MPZ.match(code)
                        if am:
                            dst = _REG64.get(am.group(1).lower())
                            if dst:
                                mpz_src[dst] = (dst, dst in fresh_regs, dst in raw_regs)
                                fresh_regs.discard(dst)
                                raw_regs.discard(dst)
                            continue

                        # 4. Frame/stack slot transfers
                        sm = GMP_STORE_SLOT.match(code)
                        if sm:
                            slot, sreg = sm.group(1), _REG64.get(sm.group(2).lower())
                            if sreg:
                                if sreg in fresh_regs:
                                    fresh_slots.add(slot)
                                    raw_slots.discard(slot)
                                elif sreg in raw_regs:
                                    raw_slots.add(slot)
                                    fresh_slots.discard(slot)
                                else:
                                    fresh_slots.discard(slot)
                                    raw_slots.discard(slot)
                                slot_src_reg[slot] = sreg
                            continue
                        lm2 = GMP_LOAD_SLOT.match(code)
                        if lm2:
                            dst = _REG64.get(lm2.group(1).lower())
                            slot = lm2.group(2)
                            if dst:
                                mpz_src.pop(dst, None)
                                if slot in fresh_slots:
                                    fresh_regs.add(dst)
                                    raw_regs.discard(dst)
                                elif slot in raw_slots:
                                    raw_regs.add(dst)
                                    fresh_regs.discard(dst)
                                else:
                                    fresh_regs.discard(dst)
                                    raw_regs.discard(dst)
                            continue
                        pm = GMP_PUSH_R.match(code)
                        if pm:
                            sreg = _REG64.get(pm.group(1).lower())
                            if sreg:
                                if sreg in fresh_regs:
                                    fresh_slots.add('<rsp>')
                                    raw_slots.discard('<rsp>')
                                elif sreg in raw_regs:
                                    raw_slots.add('<rsp>')
                                    fresh_slots.discard('<rsp>')
                                else:
                                    fresh_slots.discard('<rsp>')
                                    raw_slots.discard('<rsp>')
                                slot_src_reg['<rsp>'] = sreg
                            continue
                        lrm = GMP_LOAD_RSP.match(code)
                        if lrm:
                            dst = _REG64.get(lrm.group(1).lower())
                            if dst:
                                mpz_src.pop(dst, None)
                                if '<rsp>' in fresh_slots:
                                    fresh_regs.add(dst)
                                    raw_regs.discard(dst)
                                elif '<rsp>' in raw_slots:
                                    raw_regs.add(dst)
                                    fresh_regs.discard(dst)
                                else:
                                    fresh_regs.discard(dst)
                                    raw_regs.discard(dst)
                            continue

                        # 5. Register-to-register move
                        mm = GMP_MOV_RR.match(code)
                        if mm:
                            dst = _REG64.get(mm.group(1).lower())
                            sreg = _REG64.get(mm.group(2).lower())
                            if dst and sreg:
                                if sreg in mpz_src:
                                    mpz_src[dst] = mpz_src[sreg]
                                else:
                                    mpz_src.pop(dst, None)
                                if sreg in fresh_regs:
                                    fresh_regs.add(dst)
                                    raw_regs.discard(dst)
                                elif sreg in raw_regs:
                                    raw_regs.add(dst)
                                    fresh_regs.discard(dst)
                                else:
                                    fresh_regs.discard(dst)
                                    raw_regs.discard(dst)
                            continue

                        # 6. Any other write to a register kills its tracked provenance
                        wm = GMP_WRITE_REG.match(code)
                        if wm:
                            dst = _REG64.get(wm.group(1).lower())
                            if dst:
                                mpz_src.pop(dst, None)
                                fresh_regs.discard(dst)
                                raw_regs.discard(dst)

                    cur_name = None
                    body_lines = []
                else:
                    body_lines.append(raw)
    return bad


def check_dead_data_symbols(files, headers):
    """Flag .bss/.data/.rodata labels referenced nowhere outside their own definition."""
    bad = []
    # Count identifier tokens across all hand-written + generated .asm and .inc
    # files (excluding comments) so cross-file and macro uses are seen.
    all_paths = list(set(files + headers + glob.glob('src/**/*.asm', recursive=True)))
    tok_re = re.compile(r'[A-Za-z_][A-Za-z0-9_]*')
    counts = {}
    texts = {}
    for p in all_paths:
        src = open(p).read()
        texts[p] = src
        for line in src.split('\n'):
            code = line.split(';')[0]
            for tok in tok_re.findall(code):
                counts[tok] = counts.get(tok, 0) + 1

    sec_re = re.compile(r'^\s*section\s+(\.\w+)')
    lbl_re = re.compile(r'^([A-Za-z_][A-Za-z0-9_]*):\s*(?:res[bwdqt]|d[bwdqt]|times\b|$)')
    glob_re = re.compile(r'^\s*global\s+([A-Za-z_][A-Za-z0-9_]*)')
    for p in files:
        sec = None
        lines = texts[p].split('\n')
        gset = set()
        for line in lines:
            gm = glob_re.match(line.split(';')[0])
            if gm:
                gset.add(gm.group(1))
        for n, line in enumerate(lines, 1):
            code = line.split(';')[0]
            sm = sec_re.match(code)
            if sm:
                sec = sm.group(1)
                continue
            if sec not in ('.bss', '.data', '.rodata'):
                continue
            lm = lbl_re.match(code)
            if lm:
                name = lm.group(1)
                expected = 2 if name in gset else 1
                if counts.get(name, 0) <= expected:
                    bad.append((p, n,
                                "dead %s symbol %s" % (sec, name),
                                "referenced nowhere; delete it or use alignb for padding"))
    return bad


def check_dead_vocab(files, headers):
    """Ban obsolete pre-NaN-box vocabulary (TAG_*, edx = tag) in comments/code."""
    bad = []
    dead_re = re.compile(
        r'\bTAG_(?:PTR|BOOL|INT|FLOAT|NONE|NULL|STR|SMALLINT|OBJ|IMM)\b'
        r'|edx\s*=\s*tag\b|tag\s+in\s+edx\b'
        r'|rcx\s*=\s*left\s+tag|r8\s*=\s*right\s+tag'
        r'|edx\s*=\s*left_tag|ecx\s*=\s*right_tag'
        r'|fat[- ]value|result\s+tag\b|holds\s+return\s+tag',
        re.I)
    for p in files + headers:
        for n, line in enumerate(open(p), 1):
            m = dead_re.search(line)
            if m:
                bad.append((p, n,
                            "obsolete pre-NaN-box vocabulary: %r" % m.group(0),
                            "Values are single 64-bit NaN-boxed words; update the comment"))
    return bad


VALID_RETURNS = {'owned', 'borrowed', 'value', 'status', 'void', 'ptr'}

def check_returns_contract(files):
    """Validate machine-readable `;; Returns: <kind>` docblock annotations."""
    bad = []
    ret_re = re.compile(r'^;;\s*Returns:\s*(\S+)')
    for p in files:
        for n, line in enumerate(open(p), 1):
            m = ret_re.match(line)
            if m and m.group(1) not in VALID_RETURNS:
                bad.append((p, n,
                            "unknown Returns contract %r" % m.group(1),
                            "use one of: " + ", ".join(sorted(VALID_RETURNS))))
    return bad


def check_unused_macros(files, headers):
    """Forbid a %macro or %define in a header that nothing uses.

    A header macro with no user is vocabulary a reader has to learn for
    nothing, and it rots: no build ever expands it, so nothing notices when
    the code it was written against changes.  A name is used when it appears
    as a token in any .asm or .inc (comments stripped) other than on its own
    definition line.  Names that a %+ paste builds (the `_R32_%+reg` family)
    count as used when the pasted prefix appears.
    """
    bad = []
    tok_re = re.compile(r'[A-Za-z_][A-Za-z0-9_]*')
    def_re = re.compile(r'^\s*%(?:i?macro|[ix]?define)\s+([A-Za-z_][A-Za-z0-9_]*)')
    paste_re = re.compile(r'([A-Za-z_][A-Za-z0-9_]*)\s*%\+')
    counts = {}
    pasted = set()
    for p in set(files + headers + glob.glob('src/**/*.asm', recursive=True)):
        for line in open(p):
            code = line.split(';')[0]
            pasted.update(paste_re.findall(code))
            name = def_re.match(code)
            for tok in tok_re.findall(code):
                if name and tok == name.group(1):
                    continue
                counts[tok] = counts.get(tok, 0) + 1
    for p in headers:
        for n, line in enumerate(open(p), 1):
            m = def_re.match(line.split(';')[0])
            if not m:
                continue
            name = m.group(1)
            if counts.get(name, 0) or any(name.startswith(x) for x in pasted):
                continue
            if name.endswith('_INC') or name.startswith('__'):
                continue                # include guards
            bad.append((p, n, "unused header macro %s" % name,
                        "nothing expands it; delete it"))
    return bad


def check_asm_init(files):
    """Forbid an explicit ASM_INIT: macros.inc invokes it once for every file.

    A second invocation only switches to .text, so it reads as setup it is
    not; write `section .text` when that is what is meant.
    """
    bad = []
    for p in files:
        for n, line in enumerate(open(p), 1):
            if re.match(r'^\s*ASM_INIT\s*(;.*)?$', line):
                bad.append((p, n, "explicit ASM_INIT",
                            "macros.inc already runs it; use `section .text`"))
    return bad


ORPHAN_INSN = re.compile(
    r'^\s+(?!(?:db|dw|dd|dq|dt|do|dy|resb|resw|resd|resq|rest|reso|resy|'
    r'times|align|alignb|extern|global|static|section|default|bits|cpu|'
    r'istruc|iend|at)\b)[a-z][a-z0-9]*\b')


def check_orphan_code(files):
    """Every instruction in an executable section sits between a DEF_FUNC*
    and its END_FUNC.

    Code after an END_FUNC -- a shared error stub, a tail two functions jump
    into -- has no symbol size, so no rule here and no probe over the binary
    judges it: alignment, callee-saved balance, must-check and docblocks all
    pass over it.  Move the END_FUNC down to take it in, or make it a
    function of its own.  %macro bodies and struc definitions are not code.
    """
    bad = []
    for p in files:
        in_fn = in_macro = in_struc = False
        sec = '.text'
        for n, line in enumerate(open(p), 1):
            c = line.split(';', 1)[0].rstrip()
            t = c.strip()
            if t.startswith('%macro'):
                in_macro = True
                continue
            if t.startswith('%endmacro'):
                in_macro = False
                continue
            if in_macro:
                continue
            if re.match(r'^struc\b', t):
                in_struc = True
                continue
            if re.match(r'^endstruc\b', t):
                in_struc = False
                continue
            m = re.match(r'^\[?section\s+([^\s\]]+)', t)
            if m:
                sec = m.group(1)
                continue
            if re.match(r'^DEF_FUNC\w*\s', c):
                in_fn = True
                continue
            if re.match(r'^END_FUNC\b', c):
                in_fn = False
                continue
            if in_fn or in_struc or not sec.startswith('.text'):
                continue
            if ORPHAN_INSN.match(c):
                bad.append((p, n, "instruction outside any function: %s" % t,
                            "move END_FUNC below it, or wrap it in a"
                            " DEF_FUNC_BARE_LOCAL with a docblock"))
    return bad


UNREACH_TERM = re.compile(r'^(?:jmp|ret|ud2|RAISE\w*|DISPATCH\w*)\b')
ANY_LABEL = re.compile(r'^\s*([.A-Za-z_][\w.]*):')


def check_unreachable_labels(files):
    """A local label that nothing names, placed straight after an
    unconditional jmp/ret/RAISE/DISPATCH, heads dead code.

    Nothing can reach it: control does not fall in, and no branch names it.
    The tree had 44 such blocks, most of them arms of refactors long finished
    -- the fat-value bool/None tags, f-string and int-subclass paths moved
    elsewhere -- each still reading as live error handling.  A label between
    the terminator and this one is an entry, so what follows it is live.
    """
    bad = []
    for p in files:
        src = open(p).read()
        infn = False
        prev = None
        for n, line in enumerate(src.split('\n'), 1):
            c = line.split(';', 1)[0].rstrip()
            t = c.strip()
            if re.match(r'^DEF_FUNC\w*\s', c):
                infn, prev = True, None
                continue
            if re.match(r'^END_FUNC\b', c):
                infn = False
                continue
            if not infn or not t:
                continue
            m = ANY_LABEL.match(c)
            if m:
                lab = m.group(1)
                if (lab.startswith('.') and prev and UNREACH_TERM.match(prev)
                        and len(re.findall(re.escape(lab) + r'\b', src)) == 1):
                    bad.append((p, n, "unreachable label %s" % lab,
                                "nothing jumps here and `%s` above does not"
                                " fall through; delete the block" % prev))
                prev = None
                continue
            prev = t
    return bad


def check_syscall_numbers(files):
    """Linux syscall numbers live in src/include/syscall.inc, once.

    A local `SYS_x equ N` duplicates it (NASM accepts an identical
    redefinition silently, so a wrong copy is the only kind that shows), and
    a bare number loaded for `syscall` names nothing at all.
    """
    bad = []
    for p in files:
        if p.endswith('src/include/syscall.inc'):
            continue
        prev = None
        for n, line in enumerate(open(p), 1):
            c = line.split(';', 1)[0].rstrip()
            t = c.strip()
            if re.match(r'^SYS_\w+\s+equ\b', t):
                bad.append((p, n, "local syscall number: %s" % t,
                            "use the name from syscall.inc"))
            if t == 'syscall' and prev and re.match(
                    r'^mov\s+[er]ax\s*,\s*(?:0x[0-9a-fA-F]+|\d+)$', prev[1]):
                bad.append((p, prev[0], "raw syscall number: %s" % prev[1],
                            "load a SYS_* name from syscall.inc"))
            if t and not t.endswith(':'):
                prev = (n, t)
    return bad


HAND_EPILOGUE = re.compile(r'^(?:pop\s+\w+|leave|ret)$')
HAND_SINGLETON = re.compile(
    r'^lea\s+(\w+),\s*\[rel (none_singleton|bool_true|bool_false)\]$')


def check_hand_inlined(files):
    """Idioms that a macro spells must be spelled with the macro.

      lea REG, [rel none_singleton]             -> LOAD_NONE REG
      lea rax, [rel bool_true|bool_false|none_singleton] then an epilogue
                                                -> RET_TRUE / RET_FALSE / RET_NONE
      call F / test rax, rax / jz L, F has `Fails: 0`   -> ERR_NULL L
      xor eax, eax then an epilogue, in a `Fails: 0` function -> RET_NULL

    The macros expand to exactly these bytes; the names say WHY: an error
    exit, a None, a NULL return.  src/pyo/singleton.asm, which defines the
    singletons, is exempt.
    """
    _, funcs, _ = _raise_map()
    fails0 = {n for n, f in funcs.items()
              if f.fails is not None and str(f.fails).strip() == '0'}
    bad = []
    for p in files:
        if p.endswith('src/pyo/singleton.asm'):
            continue
        lines = open(p).read().split('\n')
        code = [l.split(';', 1)[0].strip() for l in lines]
        cur = None
        in_macro = False
        for i, c in enumerate(code):
            if c.startswith('%macro'):
                in_macro = True
            elif c.startswith('%endmacro'):
                in_macro = False
            m = re.match(r'^DEF_FUNC\w*\s+([A-Za-z_]\w*)', lines[i])
            if m:
                cur = m.group(1)
            if in_macro or not c:
                continue
            # the next instruction, skipping blank lines but not a comment
            # line: a comment between the two says they are not one idiom
            j = i + 1
            while j < len(lines) and not lines[j].strip():
                j += 1
            epi = j < len(code) and bool(HAND_EPILOGUE.match(code[j]))
            m = HAND_SINGLETON.match(c)
            if m:
                reg, sym = m.groups()
                if reg == 'rax' and epi:
                    want = {'none_singleton': 'RET_NONE', 'bool_true': 'RET_TRUE',
                            'bool_false': 'RET_FALSE'}[sym]
                elif sym == 'none_singleton':
                    want = 'LOAD_NONE %s' % reg
                else:
                    continue
                bad.append((p, i + 1, "hand-inlined `%s`" % c, "write %s" % want))
            elif c == 'xor eax, eax' and cur in fails0 and epi:
                bad.append((p, i + 1, "hand-inlined NULL return in %s" % cur,
                            "write RET_NULL"))
            else:
                mc = re.match(r'^call\s+([A-Za-z_]\w*)$', c)
                if mc and mc.group(1) in fails0 and i + 2 < len(code) \
                        and code[i + 1] == 'test rax, rax' \
                        and re.match(r'^jz\s+\S+$', code[i + 2]):
                    bad.append((p, i + 2, "hand-inlined error check after `call %s`"
                                % mc.group(1), "write ERR_NULL"))
    return bad


def check_narrow_exports(files):
    """A DEF_FUNC / DEF_FUNC_BARE whose name no other file mentions must be
    DEF_FUNC_LOCAL / DEF_FUNC_BARE_LOCAL.

    The global symbol table is the module interface: a function exported
    for nobody invites a caller the file never planned for, and hides which
    helpers are internal.  "Mentions" is any token in another .asm, .inc,
    .py or .sh under src/ or tests/ (asm comments stripped), inactive
    %ifdef arms included; a name in a %+-pasted family is exempt, and so is
    one whose DEF line says `; lint: exported` (a header macro externs it).
    """
    tok_re = re.compile(r'[A-Za-z_][A-Za-z0-9_]*')
    paste_re = re.compile(r'([A-Za-z_][A-Za-z0-9_]*)\s*%\+')
    seen_in = {}
    pasted = set()
    paths = set(files + glob.glob('src/**/*.inc', recursive=True)
                + glob.glob('src/**/*.py', recursive=True)
                + glob.glob('tests/**/*.py', recursive=True)
                + glob.glob('tests/**/*.sh', recursive=True))
    for p in paths:
        is_asm = p.endswith(('.asm', '.inc'))
        for line in open(p, errors='replace'):
            code = line.split(';', 1)[0] if is_asm else line
            pasted.update(paste_re.findall(code))
            for tok in tok_re.findall(code):
                seen_in.setdefault(tok, set()).add(p)
    bad = []
    def_re = re.compile(r'^DEF_FUNC(_BARE)?\s+([A-Za-z_]\w*)(?![\w%])')
    for p in files:
        for n, line in enumerate(open(p), 1):
            m = def_re.match(line)
            if not m or '%' in line.split(';', 1)[0] or 'lint: exported' in line:
                continue
            name = m.group(2)
            if seen_in.get(name, set()) - {p}:
                continue
            if any(name.startswith(x) for x in pasted):
                continue
            bad.append((p, n, "%s is exported but no other file names it" % name,
                        "use DEF_FUNC%s_LOCAL" % (m.group(1) or '')))
    return bad


def check_rodata_strings(files):
    """Constant string literals belong in section .rodata, not section .data.

    Writable .data should hold only mutable state and pointer tables (such as
    PyTypeObject).  Waive a genuinely writable byte payload with
    `; lint: mutable`.
    """
    bad = []
    str_db_re = re.compile(r'\bdb\s+["\']')
    for path in files:
        section = '.text'
        in_struc = False
        in_macro = False
        for n, line in enumerate(open(path), 1):
            code = line.split(';')[0].strip()
            if not code:
                continue
            if code.startswith('%macro'):
                in_macro = True
                continue
            if code.startswith('%endmacro'):
                in_macro = False
                continue
            if in_macro:
                continue
            if re.match(r'^struc\b', code):
                in_struc = True
                continue
            if re.match(r'^endstruc\b', code):
                in_struc = False
                continue
            if in_struc:
                continue
            m = re.match(r'^section\s+(\.\S+)', code)
            if m:
                section = m.group(1)
                continue
            if section == '.data' and str_db_re.search(code):
                if 'lint: mutable' in line:
                    continue
                bad.append((path, n,
                            "string literal in section .data",
                            "move it to `section .rodata` (or waive with `; lint: mutable`)"))
    return bad


def check_method_naming(files):
    """Type and module methods use `<type>_method_<name>`, not `_m_` or `_dunder_`.

    Keeping one naming scheme makes methods searchable across files.  Waive a
    genuine internal helper whose name happens to contain `_dunder_` or `_m_`
    with `; lint: not-a-method`.
    """
    bad = []
    def_re = re.compile(r'^DEF_FUNC(?:_BARE_LOCAL|_BARE|_LOCAL)?\s+([^\s,;]+)')
    for path in files:
        for n, line in enumerate(open(path), 1):
            m = def_re.match(line)
            if not m:
                continue
            if 'lint: not-a-method' in line:
                continue
            name = m.group(1)
            if '_m_' in name or '_dunder_' in name:
                bad.append((path, n,
                            "method %s uses legacy `_m_` or `_dunder_` naming" % name,
                            "rename it to `<type>_method_<name>` (or waive helper with `; lint: not-a-method`)"))
    return bad


_ARG_RAW_RE = re.compile(
    r'\[\s*(r(?:ax|bx|cx|dx|si|di|8|9|10|11|12|13|14|15))\s*\+\s*(\d+)\s*\]')


def _find_entry_arg_reg(fn, doc_lines):
    """Return 'rdi' or 'rsi' if fn receives a Value* args vector, else None."""
    doc = '\n'.join(doc_lines)
    if re.search(r'\brsi\s*=\s*(?:[^,\n]*\b)?args\b', doc):
        return 'rsi'
    if re.search(r'\brdi\s*=\s*(?:[^,\n]*\b)?args\b', doc):
        return 'rdi'
    if re.search(r'\(\s*(?:[^,)]*\b)?args\b', doc):
        return 'rdi'
    if re.search(r'\(\s*[^,)]+,\s*(?:[^,)]*\b)?args\b', doc):
        return 'rsi'
    if (fn.startswith('builtin_') or '_method_' in fn) and not re.search(r'\brdi\s*=', doc):
        if (not fn.startswith(('builtin_func_', 'builtin_module_'))
                and not re.search(
                    r'\(\s*(?:self|obj|type|cls|str|dict|list|tuple|set|name|impl|fn|func)\b',
                    doc)):
            return 'rdi'
        if '_method_' in fn and re.search(r'\(\s*self\b', doc):
            return 'rdi'
    return None


def _find_arg_slot_sites(path):
    """Find raw `[reg + 8*N]` accesses on registers provably holding `args`."""
    lines = open(path).read().splitlines()
    hits = []
    i = 0
    while i < len(lines):
        m = re.match(r'^DEF_FUNC(?:_BARE_LOCAL|_BARE|_LOCAL)?\s+(\w+)', lines[i])
        if not m:
            i += 1
            continue
        fn = m.group(1)
        j = i - 1
        while j >= 0:
            s = lines[j].strip()
            if (not s or s.startswith(('global ', 'extern ', 'align '))
                    or re.match(r'^\w+\s+equ\b', s)
                    or (s.startswith(';') and not s.startswith(';;'))):
                j -= 1
                continue
            break
        doc = []
        while j >= 0 and lines[j].startswith(';;'):
            doc.append(lines[j])
            j -= 1
        arg_reg = _find_entry_arg_reg(fn, doc)
        end = i + 1
        while end < len(lines) and not lines[end].startswith('END_FUNC'):
            end += 1
        if arg_reg:
            insns = []
            labels = {}
            for k in range(i + 1, end):
                code = lines[k].split(';')[0].strip()
                if not code or code.startswith('%'):
                    continue
                lm = re.match(r'^(\.?\w+):(.*)$', code)
                if lm:
                    labels[lm.group(1)] = len(insns)
                    rest = lm.group(2).strip()
                    if rest:
                        insns.append((k + 1, rest, lines[k]))
                else:
                    insns.append((k + 1, code, lines[k]))
            if insns:
                in_state = {}
                q = deque([(0, frozenset([arg_reg]), frozenset())])
                while q:
                    pc, regs, slots = q.popleft()
                    if pc < 0 or pc >= len(insns):
                        continue
                    if pc in in_state:
                        old_r, old_s = in_state[pc]
                        nr, ns = old_r & regs, old_s & slots
                        if (nr, ns) == (old_r, old_s):
                            continue
                        regs, slots = nr, ns
                    in_state[pc] = (regs, slots)
                    ln, code, raw = insns[pc]
                    nr, ns = set(regs), set(slots)
                    sm = re.match(r'^mov\s+(?:qword\s+)?(\[rbp\s*-\s*[^\]]+\])\s*,\s*(r\w+)$', code)
                    lm = re.match(r'^mov\s+(r\w+)\s*,\s*(?:qword\s+)?(\[rbp\s*-\s*[^\]]+\])$', code)
                    mm = re.match(r'^mov\s+(r\w+)\s*,\s*(r\w+)$', code)
                    kw = re.match(r'^lea\s+(r\w+)\s*,\s*\[rbp\s*-\s*\w*KW\w*\]$', code)
                    if sm:
                        slot, src = re.sub(r'\s+', '', sm.group(1)), sm.group(2)
                        if src in nr:
                            ns.add(slot)
                        else:
                            ns.discard(slot)
                    elif lm:
                        dst, slot = lm.group(1), re.sub(r'\s+', '', lm.group(2))
                        if slot in ns:
                            nr.add(dst)
                        else:
                            nr.discard(dst)
                    elif mm:
                        dst, src = mm.group(1), mm.group(2)
                        if src in nr:
                            nr.add(dst)
                        else:
                            nr.discard(dst)
                    elif kw:
                        nr.add(kw.group(1))
                    elif re.match(r'^(?:call\s+|DECREF|SET_EXC|FAIL|V_PACK_I64|VPUSH_INT|BLOCKING_CALL|ALLOW_THREADS)', code):
                        nr -= _CALLER_SAVED
                    elif re.match(r'^(?:mov|movzx|movsx|movsxd|lea|xor|add|sub|and|or|shl|shr|sar|imul|inc|dec|neg|not|pop)\s+(r\w+|e\w+)', code):
                        r = re.match(r'^\w+\s+(r\w+|e\w+)', code).group(1)
                        if r.startswith('e'):
                            r = 'r' + r[1:]
                        elif r.endswith('d') and r.startswith('r'):
                            r = r[:-1]
                        nr.discard(r)
                    fr, fs = frozenset(nr), frozenset(ns)
                    if re.match(r'^(?:ret|ud2|hlt|RAISE|FAIL)\b', code):
                        continue
                    jm = _CFG_JMP_RE.match(code)
                    if jm:
                        if jm.group(1) in labels:
                            q.append((labels[jm.group(1)], fr, fs))
                        continue
                    jcm = _CFG_JCC_RE.match(code)
                    if jcm:
                        if jcm.group(1) in labels:
                            q.append((labels[jcm.group(1)], fr, fs))
                        q.append((pc + 1, fr, fs))
                        continue
                    ml = re.search(r'(?:^|\s|,)(\.\w+)\s*$', code)
                    if ml and ml.group(1) in labels:
                        q.append((labels[ml.group(1)], fr, fs))
                    q.append((pc + 1, fr, fs))
                for pc, (regs, _) in sorted(in_state.items()):
                    ln, code, raw = insns[pc]
                    if 'lint: raw-offset' in raw:
                        continue
                    for rm in _ARG_RAW_RE.finditer(code):
                        reg, off = rm.group(1), int(rm.group(2))
                        if reg in regs and off % 8 == 0 and 0 < off <= 120:
                            hits.append((path, ln, fn, reg, off))
        i = end + 1
    return hits


def check_arg_slots(files):
    """Built-ins and methods must index `args` with named ARG1..ARG15 constants,
    not raw `[reg + 8*N]` offsets.

    Uses a conservative must-hold CFG pass over `args` registers and frame
    slots.  Waive non-arg buffer arithmetic with `; lint: raw-offset`.
    """
    bad = []
    for path in files:
        for p, ln, fn, reg, off in _find_arg_slot_sites(path):
            bad.append((p, ln,
                        "raw argument-vector offset [%s + %d] in %s" % (reg, off, fn),
                        "use [%s + ARG%d] (or a named equ)" % (reg, off // 8)))
    return bad


_L_GPRS = ('rax', 'rbx', 'rcx', 'rdx', 'rsi', 'rdi', 'rbp', 'rsp',
           'r8', 'r9', 'r10', 'r11', 'r12', 'r13', 'r14', 'r15')
_L_SYSV_ARGS = ('rdi', 'rsi', 'rdx', 'rcx', 'r8', 'r9')
_L_REG_CANON = {r: r for r in _L_GPRS}
for _b, _als in (
    ('rax', ('eax', 'ax', 'al', 'ah')), ('rbx', ('ebx', 'bx', 'bl', 'bh')),
    ('rcx', ('ecx', 'cx', 'cl', 'ch')), ('rdx', ('edx', 'dx', 'dl', 'dh')),
    ('rsi', ('esi', 'si', 'sil')), ('rdi', ('edi', 'di', 'dil')),
    ('rbp', ('ebp', 'bp', 'bpl')), ('rsp', ('esp', 'sp', 'spl')),
):
    for _a in _als:
        _L_REG_CANON[_a] = _b
for _i in range(8, 16):
    _r = 'r%d' % _i
    for _s in ('d', 'w', 'b'):
        _L_REG_CANON[_r + _s] = _r
_L_FULL_WRITE = (set(_L_GPRS)
                 | {'eax', 'ebx', 'ecx', 'edx', 'esi', 'edi', 'ebp', 'esp'}
                 | {'r%dd' % i for i in range(8, 16)})
_L_ALL_GPRS = frozenset(_L_GPRS)
_L_REG_TOK = re.compile(r'\b(' + '|'.join(sorted(_L_REG_CANON, key=len, reverse=True)) + r')\b')


def _liveness_regs_in(expr):
    return {_L_REG_CANON[m] for m in _L_REG_TOK.findall(expr)}


def _collect_callee_info(files):
    """Map DEF_FUNC* name -> (is_preserve, arg_regs_set) from docblocks."""
    scan = set(files)
    if os.path.isdir('src'):
        scan |= {p for p in glob.glob('src/**/*.asm', recursive=True) if p not in GENERATED}
    info = {}
    for f in sorted(scan):
        lines = open(f).read().splitlines()
        for i, line in enumerate(lines):
            m = re.match(r'^DEF_FUNC(?:_BARE_LOCAL|_BARE|_LOCAL)?\s+(\w+)', line)
            if not m:
                continue
            fn = m.group(1)
            j = i - 1
            while j >= 0:
                s = lines[j].strip()
                if (not s or s.startswith(('global ', 'extern ', 'align '))
                        or re.match(r'^\w+\s+equ\b', s)
                        or (s.startswith(';') and not s.startswith(';;'))):
                    j -= 1
                    continue
                break
            doc = []
            while j >= 0 and lines[j].startswith(';;'):
                doc.append(lines[j])
                j -= 1
            doc_s = '\n'.join(doc)
            is_pres = bool(re.search(r'ABI:\s*preserve\b', doc_s))
            sig = ''
            for dl in doc:
                if '->' in dl and '(' in dl:
                    sig = dl.split('->')[0]
                    break
            if sig:
                in_p = sig[sig.find('(') + 1:sig.rfind(')')] if ')' in sig else sig
                named = {_L_REG_CANON[r] for r in _L_REG_TOK.findall(in_p)}
                if named:
                    args = named
                elif not in_p.strip() or in_p.strip() == 'void':
                    args = set()
                else:
                    nparams = len([x for x in in_p.split(',') if x.strip()])
                    args = set(_L_SYSV_ARGS[:min(nparams, 6)])
            else:
                args = set(_L_SYSV_ARGS)
            info[fn] = (is_pres, args)
    return info


def _inst_use_def(code, callee_info):
    parts = code.split(None, 1)
    if not parts:
        return set(), set()
    mn = parts[0]
    ops = [x.strip() for x in parts[1].split(',')] if len(parts) > 1 else []
    if mn in ('extern', 'global', 'align', 'COLD_BEGIN', 'COLD_END', 'nop', 'ud2',
              'hlt', 'cld', 'mfence', 'lfence', 'sfence', 'pause', 'NORETURN_ALIGN'):
        return set(), set()
    if mn == 'call' and len(ops) == 1:
        tgt = ops[0]
        if tgt in callee_info:
            is_pres, args = callee_info[tgt]
            if is_pres:
                return set(args), set()
            return set(args), set(_CALLER_SAVED) - set(args)
        if re.match(r'^[a-zA-Z_]\w*$', tgt):
            return set(_L_SYSV_ARGS) | {'rax'}, {'r10', 'r11'}
        return set(_L_ALL_GPRS), set()
    if mn in ('mov', 'movzx', 'movsx', 'movsxd', 'lea', 'cmove', 'cmovne',
              'cmovz', 'cmovnz', 'cmovl', 'cmovle', 'cmovg', 'cmovge',
              'cmova', 'cmovae', 'cmovb', 'cmovbe') and len(ops) == 2:
        dst, src = ops
        u = _liveness_regs_in(src)
        if mn.startswith('cmov') or '[' in dst:
            return u | _liveness_regs_in(dst), set()
        if dst in _L_FULL_WRITE:
            return u, {_L_REG_CANON[dst]}
        return u | _liveness_regs_in(dst), set()
    if mn == 'xor' and len(ops) == 2 and ops[0] == ops[1] and ops[0] in _L_FULL_WRITE:
        return set(), {_L_REG_CANON[ops[0]]}
    if mn in ('cmp', 'test', 'add', 'sub', 'and', 'or', 'xor', 'shl', 'shr', 'sar',
              'rol', 'ror', 'imul', 'bt', 'bts', 'btr', 'btc', 'adc', 'sbb', 'xadd',
              'xchg', 'inc', 'dec', 'neg', 'not', 'bsf', 'bsr', 'tzcnt', 'popcnt', 'bswap'):
        return _liveness_regs_in(code[len(mn):]), set()
    if mn.startswith('set'):
        return _liveness_regs_in(code[len(mn):]), set()
    if mn == 'push':
        return _liveness_regs_in(code[len(mn):]) | {'rsp'}, set()
    if mn == 'pop' and len(ops) == 1 and ops[0] in _L_FULL_WRITE:
        return {'rsp'}, {_L_REG_CANON[ops[0]]}
    if mn in ('movq', 'movsd', 'movaps', 'movups', 'movdqu', 'movdqa', 'cvtsi2sd',
              'cvttsd2si', 'addsd', 'subsd', 'mulsd', 'divsd', 'ucomisd', 'comisd',
              'xorps', 'xorpd', 'pxor', 'pcmpeqb', 'pmovmskb', 'roundsd'):
        if len(ops) == 2 and ops[0] in _L_FULL_WRITE:
            return _liveness_regs_in(ops[1]), {_L_REG_CANON[ops[0]]}
        return _liveness_regs_in(code[len(mn):]), set()
    if mn in ('cdq', 'cqo'):
        return {'rax'}, {'rdx'}
    if mn == 'cdqe':
        return {'rax'}, set()
    if mn == 'leave':
        return {'rbp'}, {'rbp', 'rsp'}
    if mn == 'ret':
        return {'rax', 'rdx', 'rbx', 'r12', 'r13', 'r14', 'r15', 'rbp', 'rsp'}, set()
    if mn in ('DISPATCH', 'DISPATCH_SKIP'):
        return {'rbx', 'r12', 'r13', 'r15'}, {'rax', 'rcx'}
    if mn in ('DISPATCH_S1', 'DISPATCH_S1_SKIP'):
        return {'rbx', 'r12', 'r13', 'r14', 'r15'}, {'rax', 'rcx'}
    if mn in ('RAISE', 'FAIL', 'SET_EXC'):
        return set(), set()
    if mn in ('RET_NULL', 'RET_NONE', 'RET_TRUE', 'RET_FALSE'):
        return set(), {'rax'}
    if mn == 'LOAD_NONE' and len(ops) == 1 and ops[0] in _L_FULL_WRITE:
        return set(), {_L_REG_CANON[ops[0]]}
    if mn in ('CSTRING', 'CSTRING_DUNDER') and len(ops) >= 1 and ops[0] in _L_FULL_WRITE:
        return set(), {_L_REG_CANON[ops[0]]}
    if mn in ('VPUSH', 'VPUSH_PTR') and len(ops) == 1:
        return _liveness_regs_in(ops[0]) | {'r13'}, set()
    if mn in ('VPOP', 'VPEEK') and len(ops) == 1 and ops[0] in _L_FULL_WRITE:
        return {'r13'}, {_L_REG_CANON[ops[0]]}
    if mn in ('VPUSH_NONE', 'VPUSH_NULL', 'VDROP', 'VUNDROP'):
        return {'r13'}, set()
    if mn in ('IS_NONE', 'IS_TYPE', 'IS_OBJ_TYPE', 'CMP_SYM'):
        return _liveness_regs_in(code[len(mn):]), set()
    if mn in ('V_TEST_PTR', 'V_IS_INT', 'V_IS_FLOAT', 'V_EXACT_INT_OR',
              'V_FROM_F64', 'V_FROM_F64_TMP', 'V_FROM_I64') and len(ops) >= 2 and ops[1] in _L_FULL_WRITE:
        return _liveness_regs_in(ops[0]), {_L_REG_CANON[ops[1]]}
    if mn in ('V_TO_F64', 'V_TO_I64') and len(ops) == 1:
        return _liveness_regs_in(ops[0]), set()
    if mn in ('ERR_NULL', 'ERR_PENDING', 'ERR_M1', 'ERR_NULL_JUMP',
              'ERR_PENDING_JUMP', 'ERR_M1_JUMP', 'GETATTR_HOOK_SKIP'):
        return {'rax'}, set()
    if mn in ('ERR_DICT_GET', 'ERR_DICT_IDX', 'ERR_DICT_GET_JUMP', 'ERR_DICT_IDX_JUMP'):
        return {'rax', 'rdx'}, set()
    if mn == 'PUBLISH_FRAME':
        d = {_L_REG_CANON[ops[0]]} if (len(ops) == 1 and ops[0] in _L_FULL_WRITE) else {'rdx'}
        return {'rbx', 'r12', 'r13'}, d
    if mn == 'PUBLISH_SP_VM':
        return {'r12', 'r13'}, set()
    if mn in ('INCREF_V', 'INCREF_V_VM', 'INCREF_OBJ', 'INCREF_OBJ_VM',
              'DECREF_V', 'XDECREF_V', 'DECREF_V_VM', 'XDECREF_V_VM', 'DECREF_V_LEAF',
              'DECREF_OBJ', 'DECREF_OBJ_VM', 'DECREF_OBJ_LEAF') and len(ops) == 2 and ops[1] in _L_FULL_WRITE:
        return _liveness_regs_in(ops[0]) | {'r15'}, {_L_REG_CANON[ops[1]]}
    if mn in ('INCREF', 'INCREF_VM', 'DECREF_REG', 'DECREF_REG_VM', 'DECREF', 'DECREF_VM') and len(ops) == 1:
        return _liveness_regs_in(ops[0]) | {'r15'}, set()
    if mn in ('OBJ_LOCK', 'OBJ_UNLOCK', 'OBJ_LOCK2', 'OBJ_UNLOCK2'):
        return _liveness_regs_in(code[len(mn):]), set()
    if mn in ('RT_LOCK', 'RT_UNLOCK', 'RT_LOCK_GATED', 'RT_UNLOCK_GATED',
              'IC_READ_LOCK_VM', 'IC_READ_UNLOCK_VM', 'CHECK_EVAL_SIGNALS', 'C_RECURSION_LEAVE'):
        return set(), set()
    if mn == 'LOAD_CO_NAMES' and len(ops) == 1 and ops[0] in _L_FULL_WRITE:
        return {'r15'}, {_L_REG_CANON[ops[0]]}
    if mn == 'LOAD_INST_DICT' and len(ops) >= 2 and ops[0] in _L_FULL_WRITE:
        return _liveness_regs_in(ops[1]), {_L_REG_CANON[ops[0]]}
    if mn in ('NO_KEYWORDS_RET', 'NO_KEYWORDS_TP_INIT_RET'):
        return {'rdx'}, {'rax'}
    if mn.startswith('j'):
        return set(), set()
    return set(_L_ALL_GPRS), set()


def check_dead_lea_cmp(files):
    """Flag `lea tmp, [rel sym]` + `cmp lhs, tmp` when backward CFG liveness
    proves `tmp` is dead after the compare.

    Because the binary links `-no-pie` below 2 GiB, immediate-symbol compares
    (`IS_TYPE`, `IS_OBJ_TYPE`, `IS_NONE`, `CMP_SYM`) eliminate the `lea`
    instruction and free the scratch register.  Waive intentional `lea`+`cmp`
    pairs with `; lint: keep-lea`.
    """
    callee_info = _collect_callee_info(files)
    bad = []
    for path in files:
        if path in GENERATED:
            continue
        lines = open(path).read().splitlines()
        idx = 0
        while idx < len(lines):
            m = re.match(r'^DEF_FUNC(?:_BARE_LOCAL|_BARE|_LOCAL)?\s+(\w+)([^\n]*)$', lines[idx])
            if not m:
                idx += 1
                continue
            fn, hdr = m.group(1), m.group(2)
            end = idx + 1
            while end < len(lines) and not lines[end].startswith('END_FUNC'):
                end += 1
            if '%' not in hdr and '%' not in fn:
                insns, labels, label_at = [], {}, set()
                for k in range(idx + 1, end):
                    code = lines[k].split(';')[0].strip()
                    if not code or code.startswith('%'):
                        continue
                    lm = re.match(r'^(\.?\w+):(.*)$', code)
                    if lm:
                        labels[lm.group(1)] = len(insns)
                        label_at.add(len(insns))
                        rest = lm.group(2).strip()
                        if rest:
                            insns.append((k + 1, rest, lines[k]))
                    else:
                        insns.append((k + 1, code, lines[k]))
                n = len(insns)
                if n >= 2:
                    succ = [[] for _ in range(n)]
                    uses = [set() for _ in range(n)]
                    defs = [set() for _ in range(n)]
                    for i, (ln, code, raw) in enumerate(insns):
                        uses[i], defs[i] = _inst_use_def(code, callee_info)
                        mn = code.split()[0]
                        if mn in ('ret', 'ud2', 'hlt', 'DISPATCH', 'DISPATCH_S1',
                                  'DISPATCH_SKIP', 'DISPATCH_S1_SKIP', 'RAISE', 'FAIL'):
                            continue
                        jm = _CFG_JMP_RE.match(code)
                        if jm:
                            t = labels.get(jm.group(1))
                            if t is not None and t < n:
                                succ[i].append(t)
                            else:
                                uses[i] = set(_L_ALL_GPRS)
                            continue
                        jcm = _CFG_JCC_RE.match(code)
                        if jcm:
                            t = labels.get(jcm.group(1))
                            if t is not None and t < n:
                                succ[i].append(t)
                            else:
                                uses[i] = set(_L_ALL_GPRS)
                            if i + 1 < n:
                                succ[i].append(i + 1)
                            continue
                        ml = re.search(r'(?:^|\s|,)(\.\w+)\s*$', code)
                        if ml:
                            t = labels.get(ml.group(1))
                            if t is not None and t < n:
                                succ[i].append(t)
                        if i + 1 < n:
                            succ[i].append(i + 1)
                    live_in = [set() for _ in range(n)]
                    live_out = [set() for _ in range(n)]
                    changed = True
                    while changed:
                        changed = False
                        for i in range(n - 1, -1, -1):
                            out_i = set()
                            for s in succ[i]:
                                out_i |= live_in[s]
                            in_i = uses[i] | (out_i - defs[i])
                            if out_i != live_out[i] or in_i != live_in[i]:
                                live_out[i], live_in[i] = out_i, in_i
                                changed = True
                    for i in range(n - 1):
                        if (i + 1) in label_at:
                            continue
                        ln1, c1, r1 = insns[i]
                        ln2, c2, r2 = insns[i + 1]
                        if 'lint: keep-lea' in r1 or 'lint: keep-lea' in r2:
                            continue
                        m1 = re.match(r'^lea\s+(r\w+)\s*,\s*\[rel\s+(\w+)\]$', c1)
                        if not m1:
                            continue
                        tmp, sym = m1.group(1), m1.group(2)
                        if tmp not in _L_GPRS:
                            continue
                        m2 = re.match(r'^cmp\s+(.+?)\s*,\s*%s$' % re.escape(tmp), c2)
                        if not m2:
                            continue
                        lhs = m2.group(1).strip()
                        if tmp in _liveness_regs_in(lhs) or tmp in live_out[i + 1]:
                            continue
                        if '[' in lhs:
                            hint = "use `IS_OBJ_TYPE` or `CMP_SYM qword %s, %s`" % (lhs, sym)
                        elif sym == 'none_singleton':
                            hint = "use `IS_NONE %s`" % lhs
                        elif sym.endswith(('_type', '_metatype')):
                            hint = "use `IS_TYPE %s, %s`" % (lhs, sym)
                        else:
                            hint = "use `CMP_SYM %s, %s`" % (lhs, sym)
                        bad.append((path, ln1,
                                    "dead scratch %s in `lea %s, [rel %s]` + `%s` in %s"
                                    % (tmp, tmp, sym, c2, fn),
                                    hint))
            idx = end + 1
    return bad


def check_duplicate_externs(files):
    """Forbid duplicate unconditional extern declarations within a single file."""
    bad = []
    ext_re = re.compile(r'^\s*extern\s+(.+?)\s*$')
    for p in files:
        seen = {}
        in_macro = False
        in_ifdef = 0
        for n, line in enumerate(open(p), 1):
            code = line.split(';')[0].strip()
            if code.startswith('%macro'):
                in_macro = True
                continue
            if code.startswith('%endmacro'):
                in_macro = False
                continue
            if in_macro:
                continue
            if code.startswith('%if'):
                in_ifdef += 1
                continue
            if code.startswith('%endif'):
                in_ifdef = max(0, in_ifdef - 1)
                continue
            if in_ifdef:
                continue
            m = ext_re.match(code)
            if m:
                for sym in (s.strip() for s in m.group(1).split(',') if s.strip()):
                    if sym in seen:
                        bad.append((p, n,
                                    "duplicate extern %s (first declared at line %d)" % (sym, seen[sym]),
                                    "remove the redundant extern"))
                    else:
                        seen[sym] = n
    return bad


def main():
    os.chdir(ROOT)
    sys.path.insert(0, os.path.join(ROOT, 'src', 'compiler'))
    if '--record-unwind' in sys.argv:
        check_unwind_balance(all_asm())
        print("unwind floor recorded")
        return 0
    everything = all_asm()

    fields = dword_fields(sorted(glob.glob('src/include/*.inc'))
                          + ['src/compiler/compiler.inc'])

    headers = sorted(glob.glob('src/include/*.inc')) + ['src/compiler/compiler.inc']
    nfields = type_field_count(headers)

    problems = (check_field_widths(everything, fields) + check_section(everything)
                + check_bss_align(everything)
                + check_rel(everything) + check_markers(everything)
                + check_exports(everything)
                + check_frame_offsets(everything)
                + check_separators(everything) + check_file_size(everything) + check_docblocks(everything)
                + check_text(everything) + check_guards(headers)
                + check_type_tables(everything + headers, nfields)
                + check_macro_type_tables(everything, nfields)
                + check_alignment(everything)
                + check_encoding(everything)
                + check_const_value(everything)
                + check_slot_table(everything)
                + check_unwind_balance(everything)
                + check_raise_wall(everything)
                + check_must_check(everything)
                + check_handler_alignment(everything)
                + check_tailjumps(everything)
                + check_callee_saved(everything)
                + check_saved_writes(everything)
                + check_no_split_value(everything, headers)
                + check_handler_vm_regs(everything)
                + check_lazy_publish(everything)
                + check_abi_contracts(everything)
                + check_gmp_immutability(everything)
                + check_tp_flags_writes(everything)
                + check_no_raw_ob_head(everything + headers)
                + check_dead_data_symbols(everything, headers)
                + check_dead_vocab(everything, headers)
                + check_returns_contract(everything)
                + check_unused_macros(everything, headers)
                + check_asm_init(everything)
                + check_orphan_code(everything)
                + check_unreachable_labels(everything)
                + check_syscall_numbers(everything + headers)
                + check_hand_inlined(everything)
                + check_narrow_exports(everything)
                + check_rodata_strings(everything)
                + check_method_naming(everything)
                + check_arg_slots(everything)
                + check_dead_lea_cmp(everything)
                + check_duplicate_externs(everything))
    for path, n, what, detail in problems:
        where = "%s:%d" % (path, n) if n else path
        print("%s: %s\n    %s" % (where, what, detail))
    if problems:
        print("\n%d problem(s)" % len(problems))
        return 1
    print("lint: ok (%d files tree-wide, %d headers, %d dword fields,"
          " %d-qword type tables)"
          % (len(everything), len(headers), len(fields), nfields))
    return 0

if __name__ == '__main__':
    sys.exit(main())
