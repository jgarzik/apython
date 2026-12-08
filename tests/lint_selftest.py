#!/usr/bin/env python3
"""Self-test for src/compiler/lint.py: every rule must fire on its fixtures.

A refactor that silently disables a lint rule is invisible: lint just prints
"ok".  This runs each check_* function main() calls against synthetic
fixtures under tests/lint_fixtures/<rule>/:

  bad_*.asm / bad_*.inc    must draw at least one problem from that check
  good_*.asm / good_*.inc  must draw none (the waiver form or the near miss)
  anything else            a helper the rule's invoker reads; not a fixture

A fixture's header comment may carry directives, one per line:

  ; selftest: path src/opcodes/   hand the check the fixture's path as seen
                                  from that directory (src/opcodes/../../
                                  tests/...), for rules that key on where a
                                  file lives; open() still resolves it
  ; selftest: xfail <reason>      a known lint gap: the bad fixture is a real
                                  violation the check misses.  Reported as
                                  XFAIL; if the check starts firing it is
                                  XPASS, a failure, so the marker comes off

Tree-wide checks (the raisemap-backed must_check, raise_wall, hand_inlined)
see the fixtures by adding them to raisemap's file list, and only problems
that point AT the fixture count.  Fixtures that must track PyTypeObject's
width, and the oversized file for check_file_size, are generated at run
time.  Every check main() calls must appear in RULES or SKIPPED, so a new
check without a fixture fails here.

Usage: python3 tests/lint_selftest.py [-v]
"""
import glob
import inspect
import os
import re
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
os.chdir(ROOT)
sys.path.insert(0, os.path.join(ROOT, 'src', 'compiler'))
import lint        # noqa: E402
import raisemap    # noqa: E402

FIX = 'tests/lint_fixtures'
VERBOSE = '-v' in sys.argv
HEADERS = sorted(glob.glob('src/include/*.inc')) + ['src/compiler/compiler.inc']
FIELDS = lint.dword_fields(HEADERS)
NFIELDS = lint.type_field_count(HEADERS)

# -- raisemap: add the fixtures of the tree-wide rules to its file list, and
# parse the tree once rather than once per fixture.
RAISEMAP_RULES = ('must_check', 'raise_wall', 'hand_inlined')
_extra = sorted(f for r in RAISEMAP_RULES for f in glob.glob('%s/%s/*.asm' % (FIX, r)))
_real_all_asm = raisemap.all_asm
raisemap.all_asm = lambda: _real_all_asm() + _extra
_memo = {}


def _memoize(name):
    real = getattr(raisemap, name)

    def wrapped():
        if name not in _memo:
            _memo[name] = real()
        os.chdir(ROOT)
        return _memo[name]
    setattr(raisemap, name, wrapped)


_memoize('load')
_memoize('macro_bodies')


def one(check):
    return lambda p: check([p])


RULES = {
    'field_widths':      lambda p: lint.check_field_widths([p], FIELDS),
    'section':           one(lint.check_section),
    'bss_align':         one(lint.check_bss_align),
    'rel':               one(lint.check_rel),
    'markers':           one(lint.check_markers),
    'exports':           one(lint.check_exports),
    'frame_offsets':     one(lint.check_frame_offsets),
    'separators':        one(lint.check_separators),
    'file_size':         one(lint.check_file_size),
    'docblocks':         one(lint.check_docblocks),
    'text':              one(lint.check_text),
    'guards':            one(lint.check_guards),
    'type_tables':       lambda p: lint.check_type_tables([p], NFIELDS),
    'macro_type_tables': lambda p: lint.check_macro_type_tables([p], NFIELDS),
    'alignment':         one(lint.check_alignment),
    'encoding':          one(lint.check_encoding),
    'const_value':       one(lint.check_const_value),
    'slot_table':        one(lint.check_slot_table),
    'unwind_balance':    one(lint.check_unwind_balance),
    'raise_wall':        one(lint.check_raise_wall),
    'must_check':        one(lint.check_must_check),
    'handler_alignment': one(lint.check_handler_alignment),
    'tailjumps':         one(lint.check_tailjumps),
    'callee_saved':      one(lint.check_callee_saved),
    'saved_writes':      one(lint.check_saved_writes),
    'no_split_value':    lambda p: lint.check_no_split_value([p], []),
    'handler_vm_regs':   one(lint.check_handler_vm_regs),
    'lazy_publish':      one(lint.check_lazy_publish),
    'abi_contracts':     one(lint.check_abi_contracts),
    'gmp_immutability':  one(lint.check_gmp_immutability),
    'tp_flags_writes':   one(lint.check_tp_flags_writes),
    'no_raw_ob_head':    one(lint.check_no_raw_ob_head),
    'dead_data_symbols': lambda p: lint.check_dead_data_symbols([p], HEADERS),
    'dead_vocab':        lambda p: lint.check_dead_vocab([p], []),
    'returns_contract':  one(lint.check_returns_contract),
    # the header under test is the fixture; use_*.asm beside it are its users
    'unused_macros':     lambda p: lint.check_unused_macros(
        sorted(glob.glob('%s/unused_macros/use_*.asm' % FIX)), [p]),
    'asm_init':          one(lint.check_asm_init),
    'orphan_code':       one(lint.check_orphan_code),
    'unreachable_labels': one(lint.check_unreachable_labels),
    'syscall_numbers':   one(lint.check_syscall_numbers),
    'hand_inlined':      one(lint.check_hand_inlined),
    'narrow_exports':    one(lint.check_narrow_exports),
    'rodata_strings':    one(lint.check_rodata_strings),
    'method_naming':     one(lint.check_method_naming),
    'arg_slots':         one(lint.check_arg_slots),
    'dead_lea_cmp':      one(lint.check_dead_lea_cmp),
    'duplicate_externs': one(lint.check_duplicate_externs),
}

# Rules main() runs that no fixture can reach, with the reason.  Empty today;
# a sub-rule that cannot be reached is named in UNREACHED below instead.
SKIPPED = {}

# Parts of tested rules that no fixture reaches, printed so the gap shows.
UNREACHED = {
    'lazy_publish': 'part 1 (DISPATCH must not store disp_ip/disp_sp) reads '
                    'the real src/include/macros.inc only',
    'file_size': 'the GENERATED-file exemption (fixed src/ paths)',
    'raise_wall': 'the compile.asm / comperr.asm exemption (exact paths)',
}


def gen_file_size(tmp):
    """An oversized file and one exactly at the cap."""
    out = []
    for name, size in (('bad_oversized.asm', lint.SIZE_CAP + 1),
                       ('good_at_cap.asm', lint.SIZE_CAP)):
        p = os.path.join(tmp, name)
        with open(p, 'w') as fh:
            line = '; padding' + ' ' * 70 + '\n'
            fh.write((line * (size // len(line) + 1))[:size])
        out.append(p)
    return out


def _type_table(n, label):
    return ('; generated: a static type table exactly PyTypeObject wide\n'
            'section .data\n\n%s:\n    dq 1                        ; ob_ref_local\n'
            '    times %d dq 0\n' % (label, n - 1))


def gen_type_tables(tmp):
    p = os.path.join(tmp, 'good_full_width.asm')
    with open(p, 'w') as fh:
        fh.write(_type_table(NFIELDS, 'lfx_tt_full_type'))
    return [p]


def gen_macro_type_tables(tmp):
    p = os.path.join(tmp, 'good_full_width.asm')
    with open(p, 'w') as fh:
        fh.write('%%macro LFX_MTT_FULL 1\n%%1:\n    dq 1                        ; ob_ref_local\n'
                 '    dq 0                        ; tp_name\n    times %d dq 0\n%%endmacro\n'
                 % (NFIELDS - 2))
    return [p]


GENERATED = {
    'file_size': gen_file_size,
    'type_tables': gen_type_tables,
    'macro_type_tables': gen_macro_type_tables,
}


def directives(path):
    out = {}
    for line in open(path, errors='replace'):
        m = re.match(r'^;\s*selftest:\s*(\w+)\s*(.*?)\s*$', line)
        if m:
            out[m.group(1)] = m.group(2)
    return out


def main_checks():
    """Every check_* name main() calls."""
    return set(re.findall(r'\b(check_\w+)\s*\(', inspect.getsource(lint.main)))


def run_rule(rule, tmp):
    """-> (status, notes, counts) for one rule."""
    fixtures = sorted(glob.glob('%s/%s/bad_*' % (FIX, rule))
                      + glob.glob('%s/%s/good_*' % (FIX, rule)))
    if rule in GENERATED:
        d = os.path.join(tmp, rule)
        os.makedirs(d)
        fixtures += GENERATED[rule](d)
    bad = [f for f in fixtures if os.path.basename(f).startswith('bad_')]
    if not bad:
        return 'FAIL', ['no bad_* fixture'], [], {}
    fails, xfails = [], []
    counts = {'bad': 0, 'good': 0, 'xfail': 0}
    for f in fixtures:
        d = directives(f)
        p = f
        if 'path' in d:
            up = '/'.join('..' for _ in d['path'].strip('/').split('/'))
            p = '%s/%s/%s' % (d['path'].rstrip('/'), up, f)
        probs = [x for x in RULES[rule](p)
                 if os.path.normpath(x[0]) == os.path.normpath(f)]
        name = os.path.basename(f)
        if VERBOSE:
            for x in probs:
                print('      %s: %s' % (name, x[2]))
        if name.startswith('bad_'):
            if 'xfail' in d:
                counts['xfail'] += 1
                if probs:
                    fails.append('%s: XPASS (lint fires now; drop the xfail): %s'
                                 % (name, probs[0][2]))
                else:
                    xfails.append('%s: %s' % (name, d['xfail']))
            else:
                counts['bad'] += 1
                if not probs:
                    fails.append('%s: the rule did not fire' % name)
        else:
            counts['good'] += 1
            if probs:
                fails.append('%s: fired on a good fixture: %s' % (name, probs[0][2]))
    return ('FAIL' if fails else 'PASS'), fails, xfails, counts


def main():
    called = main_checks()
    want = {'check_' + r for r in RULES} | {'check_' + r for r in SKIPPED}
    status = 0
    npass = nfail = nxfail = 0
    for c in sorted(called - want):
        print('FAIL     %-18s main() calls it; no fixtures and not SKIPPED' % c[6:])
        nfail += 1
    for d in sorted(os.listdir(FIX)):
        if d not in RULES:
            print('FAIL     %-18s fixture directory for no rule' % d)
            nfail += 1
    with tempfile.TemporaryDirectory(prefix='lint_selftest.') as tmp:
        for rule in RULES:
            if 'check_' + rule not in called:
                print('FAIL     %-18s not called by lint.main()' % rule)
                nfail += 1
                continue
            st, fails, xfails, counts = run_rule(rule, tmp)
            extra = ', %d xfail' % counts['xfail'] if counts.get('xfail') else ''
            print('%-8s %-18s (%d bad, %d good%s)'
                  % (st, rule, counts.get('bad', 0), counts.get('good', 0), extra))
            for n in fails:
                print('           ' + n)
            for n in xfails:
                print('  XFAIL    ' + n)
            if rule in UNREACHED:
                print('  untested ' + UNREACHED[rule])
            nxfail += len(xfails)
            if st == 'PASS':
                npass += 1
            else:
                nfail += 1
    for rule, why in sorted(SKIPPED.items()):
        print('SKIPPED  %-18s %s' % (rule, why))
    print('\nlint selftest: %d pass, %d fail, %d skipped, %d xfail (known lint gaps)'
          % (npass, nfail, len(SKIPPED), nxfail))
    if nfail:
        status = 1
    return status


if __name__ == '__main__':
    sys.exit(main())
