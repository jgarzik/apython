#!/usr/bin/env python3
"""Executed-instruction profile from callgrind, per function and instruction.

Aggregates the outputs of

    PYTHONHASHSEED=0 valgrind --tool=callgrind --dump-instr=yes \
        --callgrind-out-file=NAME.out ./apython case.pyc

by instruction address, prints the functions ranked by exclusive instruction
count (Ir), and for each --dump function its disassembly with the count
beside every instruction.  See doc/x86-64.md, "Measuring a change".

usage: hot_ir.py BINARY OUT... [--base EMPTY.out] [--funcs N]
                 [--dump FUNC...] [--min SHARE] [--save AGG.pkl]

--base subtracts a startup-only run from each OUT.  --save writes the
aggregate as a pickle, which is accepted in place of OUT later.  Addresses
are only meaningful against the BINARY that produced them.
"""
import sys, re, subprocess, bisect, collections, argparse, pickle, os

ap = argparse.ArgumentParser()
ap.add_argument("binary")
ap.add_argument("outs", nargs="+")
ap.add_argument("--base")
ap.add_argument("--funcs", type=int, default=60)
ap.add_argument("--dump", nargs="*", default=[])
ap.add_argument("--min", type=float, default=0.0, help="dump only insns >= this share of func")
ap.add_argument("--save")
args = ap.parse_args()

def parse(path):
    ir = collections.Counter()
    addr = 0
    skip = False
    with open(path, errors="replace") as f:
        for line in f:
            c = line[0]
            if c in "0+-*":
                parts = line.split()
                a = parts[0]
                if a.startswith("0x"):
                    addr = int(a, 16)
                elif a[0] == "+":
                    addr += int(a[1:], 16) if a[1:].startswith("0x") else int(a[1:])
                elif a[0] == "-":
                    addr -= int(a[1:], 16) if a[1:].startswith("0x") else int(a[1:])
                # '*' = same
                if skip:
                    skip = False
                    continue
                if len(parts) >= 3:
                    ir[addr] += int(parts[2])
            elif line.startswith("calls="):
                skip = True
    return ir

total = collections.Counter()
for o in args.outs:
    if o.endswith(".pkl"):
        total.update(pickle.load(open(o, "rb")))
    else:
        total.update(parse(o))
if args.base and not args.outs[0].endswith(".pkl"):
    b = parse(args.base)
    n = len(args.outs)
    for a, v in b.items():
        total[a] -= v * n
        if total[a] <= 0:
            del total[a]

# symbols
syms = []
out = subprocess.run(["readelf", "-Ws", args.binary], capture_output=True, text=True).stdout
for line in out.splitlines():
    p = line.split()
    if len(p) >= 8 and p[3] == "FUNC" and p[6] != "UND":
        syms.append((int(p[1], 16), p[7]))
syms.sort()
saddr = [s[0] for s in syms]
def func(a):
    i = bisect.bisect_right(saddr, a) - 1
    return syms[i][1] if i >= 0 else "?"

lo, hi = 0x400000, 0x2000000
byf = collections.Counter()
grand = 0
for a, v in total.items():
    if lo <= a < hi:
        byf[func(a)] += v
        grand += v
    else:
        byf["<lib>"] += v
        grand += v
if args.save:
    with open(args.save, "wb") as f:
        pickle.dump(dict(total), f)
print("TOTAL Ir (net of base): %d" % grand)
cum = 0
for name, v in byf.most_common(args.funcs):
    cum += v
    print("%12d %6.2f%% %6.2f%%  %s" % (v, 100.0 * v / grand, 100.0 * cum / grand, name))

if args.dump:
    dis = subprocess.run(["objdump", "-d", "-M", "intel", "--no-show-raw-insn", args.binary],
                         capture_output=True, text=True).stdout
    cur = None; want = set(args.dump); fnames = set(n for _, n in syms)
    for line in dis.splitlines():
        m = re.match(r"^([0-9a-f]+) <(.+)>:$", line)
        if m:
            if m.group(2) in fnames:
                cur = m.group(2)
                if cur in want:
                    print("\n== %s  (%d Ir, %.2f%%)" % (cur, byf[cur], 100.0 * byf[cur] / grand))
            elif cur in want:
                print("            %s:" % m.group(2).replace(cur, ""))
            continue
        if cur in want:
            m = re.match(r"^\s*([0-9a-f]+):\s+(.*)$", line)
            if m:
                a = int(m.group(1), 16)
                v = total.get(a, 0)
                if v >= args.min * byf[cur]:
                    print("%11s  %x: %s" % (v if v else "", a, m.group(2)))
