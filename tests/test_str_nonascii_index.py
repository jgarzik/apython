"""Test & performance gate for lazy per-string UTF-8 code-point offset index."""
import random
import threading
import time


class MyStr(str):
    pass


def test_correctness_mixed_widths():
    # Mix 1-byte, 2-byte, 3-byte, and 4-byte UTF-8 code points across > 1000 chars.
    unit = "aéb中😀cΩ文🚀d"
    assert len(unit) == 10
    s = unit * 200  # 2000 code points
    assert len(s) == 2000

    # Random indexing (forward, backward, edges)
    rng = random.Random(42)
    for _ in range(1000):
        i = rng.randrange(len(s))
        assert s[i] == unit[i % 10], f"mismatch at {i}: {s[i]!r} != {unit[i % 10]!r}"
        assert s[i - len(s)] == unit[i % 10]

    # Random slicing
    for _ in range(200):
        a = rng.randrange(len(s))
        b = rng.randrange(a, min(len(s), a + 250))
        sl = s[a:b]
        expected = "".join(unit[k % 10] for k in range(a, b))
        assert sl == expected

    # str_byte_to_cp via find / rfind / index at every boundary around chunk 64
    marker = "🚀d" + "aéb"
    pos = s.find(marker, 1000)
    assert pos == 1008
    assert s.rfind(marker) == 1988
    for cp in (0, 63, 64, 65, 127, 128, 129, 1000, 1999):
        needle = s[cp : cp + 11]
        found = s.find(needle, cp)
        assert found == cp, f"find mismatch at {cp}: got {found}"

    # str subclass with non-ASCII index
    ms = MyStr(s)
    assert ms[1234] == unit[1234 % 10]
    assert ms[1230:1240] == unit

    # In-place += on indexed string must invalidate/free old index cleanly
    t = "é" * 200
    assert t[150] == "é"
    t += "😀" * 200
    assert len(t) == 400
    assert t[199] == "é" and t[200] == "😀" and t[399] == "😀"


def test_concurrent_lazy_index_build():
    # Multiple threads racing on the first non-ASCII index of the same string.
    unit = "αβγδεζηθικ"
    errors = []
    for _ in range(10):
        s = unit * 100  # fresh unindexed string
        barrier = threading.Barrier(4)

        def worker(tid):
            try:
                barrier.wait()
                for k in range(500):
                    idx = (k * 97 + tid * 13) % len(s)
                    assert s[idx] == unit[idx % 10]
                    p = s.find("γδε", idx)
                    if p != -1:
                        assert s[p : p + 3] == "γδε"
            except BaseException as e:
                errors.append(e)

        ts = [threading.Thread(target=worker, args=(k,)) for k in range(4)]
        for t in ts:
            t.start()
        for t in ts:
            t.join()
    assert not errors, f"concurrent errors: {errors}"


def test_1m_random_indexing_is_fast():
    # Finding 7 benchmark: 1M non-ASCII code points, 20,000 random s[i] and 2,000 slices.
    # Previously took 1.778s (random s[i]) and 0.267s (random slices); with lazy
    # code-point index both should take milliseconds.
    s = ("aéb中😀" * 200_000)
    assert len(s) == 1_000_000
    rng = random.Random(123)
    idxs = [rng.randrange(1_000_000) for _ in range(20_000)]

    t0 = time.perf_counter()
    acc = 0
    for i in idxs:
        acc += ord(s[i])
    dt_idx = time.perf_counter() - t0
    assert acc > 0

    slices = [(rng.randrange(999_900), 50) for _ in range(2_000)]
    t0 = time.perf_counter()
    tot = 0
    for a, w in slices:
        tot += len(s[a : a + w])
    dt_slc = time.perf_counter() - t0
    assert tot == 100_000

    assert dt_idx < 0.25, f"20k random non-ASCII s[i] too slow: {dt_idx:.3f}s"
    assert dt_slc < 0.25, f"2k random non-ASCII slices too slow: {dt_slc:.3f}s"


if __name__ == "__main__":
    test_correctness_mixed_widths()
    test_concurrent_lazy_index_build()
    test_1m_random_indexing_is_fast()
    print("OK")
