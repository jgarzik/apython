# Normal-exit restore instructions of inlined comprehensions (SWAP + STORE_FAST
# after END_FOR) must carry the comprehension's own source span, matching both
# CPython 3.12.3 and 3.12.12.

import dis


def listcomp():
    return [x for x in range(3)]


def dictcomp():
    return {x: x + 1 for x in range(3)}


def setcomp():
    return {x for x in range(3)}


def nestedcomp():
    return [x + y for x in range(2) for y in range(2)]


for fn in (listcomp, dictcomp, setcomp, nestedcomp):
    insns = list(dis.get_instructions(fn))
    # Find the last END_FOR before RETURN_VALUE, then inspect the restore
    # SWAP / STORE_FAST instructions between END_FOR and RETURN_VALUE.
    end_for_idxs = [i for i, ins in enumerate(insns) if ins.opname == "END_FOR"]
    ret_idx = next(i for i, ins in enumerate(insns) if ins.opname == "RETURN_VALUE")
    restore = insns[end_for_idxs[-1] + 1 : ret_idx]
    print(fn.__name__, [(ins.opname, ins.positions) for ins in restore])
