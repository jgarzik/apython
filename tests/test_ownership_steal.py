# Regression tests for steal-on-success ownership transfer and single-pass
# dict.setdefault across normal, duplicate, re-entrant __del__, and error paths.
import gc
import re
import sys


def check_no_leak(label, fn):
    for _ in range(50):
        try:
            fn()
        except Exception:
            pass
    was_enabled = gc.isenabled()
    gc.disable()
    try:
        sys._clear_type_cache()
        gc.collect()
        b0 = sys.getallocatedblocks()
        N = 400
        for _ in range(N):
            try:
                fn()
            except Exception:
                pass
        sys._clear_type_cache()
        gc.collect()
        b1 = sys.getallocatedblocks()
        per_iter = (b1 - b0) // N
        assert per_iter <= 0, f"{label} leaked {per_iter} blocks/iter ({b1 - b0} over {N})"
    finally:
        if was_enabled:
            gc.enable()


# --- 1. Tracked lifetime & re-entrant __del__ on duplicate drop / overwrite ---
freed = []


class Tracked:
    def __init__(self, tag, eq_val=None, side_effect=None):
        self.tag = tag
        self.eq_val = tag if eq_val is None else eq_val
        self.side_effect = side_effect

    def __hash__(self):
        return hash(self.eq_val)

    def __eq__(self, other):
        if isinstance(other, Tracked):
            return self.eq_val == other.eq_val
        return False

    def __del__(self):
        freed.append(self.tag)
        if self.side_effect is not None:
            self.side_effect()


# Duplicate key in BUILD_MAP (dict_set_steal_kv): releases duplicate key & old val
freed.clear()
side_ran = []


def _mutate_other():
    side_ran.append(len({i: i for i in range(5)}))


def test_build_map_dup():
    k1 = Tracked("k1", eq_val=1)
    v1 = Tracked("v1", side_effect=_mutate_other)
    k2 = Tracked("k2", eq_val=1, side_effect=_mutate_other)
    v2 = Tracked("v2")
    d = {k1: v1, k2: v2}
    assert len(d) == 1
    assert d[k1] is v2
    del k1, v1, k2, v2
    # k2 (duplicate stolen key) and v1 (overwritten value) must be released
    gc.collect()
    assert "k2" in freed and "v1" in freed
    assert "k1" not in freed and "v2" not in freed
    assert side_ran == [5, 5]
    del d
    gc.collect()
    assert set(freed) == {"k1", "v1", "k2", "v2"}


test_build_map_dup()

# Mid-literal unhashable key in BUILD_MAP: releases both inserted prefix and tail
freed.clear()


def test_build_map_mid_fail():
    try:
        _ = {
            Tracked("a"): Tracked("va"),
            []: Tracked("vb"),
            Tracked("c"): Tracked("vc"),
        }
        assert False, "expected TypeError"
    except TypeError:
        pass
    gc.collect()
    assert set(freed) == {"a", "va", "vb", "c", "vc"}


test_build_map_mid_fail()

# BUILD_CONST_KEY_MAP with owned values
freed.clear()


def test_build_const_key_map():
    d = {"x": Tracked("vx"), "y": Tracked("vy"), "z": Tracked("vz")}
    assert len(d) == 3
    assert freed == []
    del d
    gc.collect()
    assert set(freed) == {"vx", "vy", "vz"}


test_build_const_key_map()

# MAP_ADD (dict comprehension): duplicates + mid-comp unhashable
freed.clear()


def test_dictcomp_dup_and_fail():
    d = {Tracked(f"k{i}", eq_val=i % 2): Tracked(f"v{i}") for i in range(6)}
    assert len(d) == 2
    gc.collect()
    # Keys k2..k5 and vals v0..v3 were dropped during comprehension
    assert {"k2", "k3", "k4", "k5", "v0", "v1", "v2", "v3"}.issubset(set(freed))
    del d
    gc.collect()
    assert len(freed) == 12

    freed.clear()
    try:
        _ = {
            (Tracked(f"ok{i}") if i < 2 else []): Tracked(f"val{i}")
            for i in range(4)
        }
        assert False
    except TypeError:
        pass
    gc.collect()
    assert set(freed) == {"ok0", "val0", "ok1", "val1", "val2"}


test_dictcomp_dup_and_fail()

# --- 2. Set steal paths: BUILD_SET, SET_ADD, SET_UPDATE, set(), frozenset() ---
freed.clear()


def test_set_steal_paths():
    # BUILD_SET duplicate with re-entrant __del__
    s = {Tracked("s1", eq_val=7), Tracked("s2", eq_val=7, side_effect=_mutate_other)}
    assert len(s) == 1
    gc.collect()
    assert freed == ["s2"]
    del s
    gc.collect()
    assert set(freed) == {"s1", "s2"}

    # BUILD_SET mid-literal unhashable
    freed.clear()
    try:
        _ = {Tracked("p1"), [], Tracked("p2")}
        assert False
    except TypeError:
        pass
    gc.collect()
    assert set(freed) == {"p1", "p2"}

    # SET_ADD (set comprehension) duplicate + error
    freed.clear()
    sc = {Tracked(f"c{i}", eq_val=i % 2) for i in range(6)}
    assert len(sc) == 2
    del sc
    gc.collect()
    assert len(freed) == 6

    freed.clear()
    try:
        _ = {Tracked(f"e{i}") if i != 2 else [] for i in range(4)}
        assert False
    except TypeError:
        pass
    gc.collect()
    assert set(freed) == {"e0", "e1"}

    # SET_UPDATE ({*gen}) error mid-stream
    freed.clear()
    try:
        _ = {*(Tracked(f"u{i}") if i != 2 else [] for i in range(4))}
        assert False
    except TypeError:
        pass
    gc.collect()
    assert set(freed) == {"u0", "u1"}

    # set(gen) and frozenset(gen)
    freed.clear()
    s2 = set(Tracked(f"g{i}", eq_val=i % 3) for i in range(8))
    fs = frozenset(Tracked(f"f{i}", eq_val=i % 3) for i in range(8))
    assert len(s2) == 3 and len(fs) == 3
    del s2, fs
    gc.collect()
    assert len(freed) == 16

    freed.clear()
    try:
        set(Tracked(f"sg{i}") if i != 2 else [] for i in range(4))
        assert False
    except TypeError:
        pass
    try:
        frozenset(Tracked(f"fg{i}") if i != 2 else [] for i in range(4))
        assert False
    except TypeError:
        pass
    gc.collect()
    assert set(freed) == {"sg0", "sg1", "fg0", "fg1"}


test_set_steal_paths()

# --- 3. List leaf/steal paths: append, extend, listcomp, list(), split, re ---
def test_list_steal_paths():
    # Growth across multiple doublings via leaf list.append
    a = []
    for i in range(300):
        a.append(i)
    assert len(a) == 300 and a[0] == 0 and a[-1] == 299

    # List comprehension (op_list_append -> list_append_steal)
    freed.clear()
    lc = [Tracked(f"lc{i}") for i in range(40)]
    assert len(lc) == 40
    del lc
    gc.collect()
    assert len(freed) == 40

    # list(gen) (list_type_call -> list_append_steal)
    freed.clear()
    lg = list(Tracked(f"lg{i}") for i in range(40))
    assert len(lg) == 40
    del lg
    gc.collect()
    assert len(freed) == 40

    # [*gen] (op_list_extend -> list_append_steal)
    freed.clear()
    le = [*(Tracked(f"le{i}") for i in range(40))]
    assert len(le) == 40
    del le
    gc.collect()
    assert len(freed) == 40

    # list.append / list.extend during sort must raise ValueError cleanly
    freed.clear()
    xs = [3, 1, 2]
    try:
        xs.sort(key=lambda v: (xs.append(Tracked(f"sort{v}")), v)[1])
        assert False
    except ValueError:
        pass
    del xs
    gc.collect()
    assert "sort3" in freed

    freed.clear()
    xs = [3, 1, 2]
    try:
        xs.sort(key=lambda v: (xs.extend(Tracked(f"ext{i}") for i in range(2)), v)[1])
        assert False
    except ValueError:
        pass
    del xs
    gc.collect()

    # str.split / str.splitlines / str.translate / re.findall / re.split
    assert "a,b,c,d".split(",") == ["a", "b", "c", "d"]
    assert "a\nb\r\nc\nd".splitlines() == ["a", "b", "c", "d"]
    assert "a\nb\r\nc".splitlines(True) == ["a\n", "b\r\n", "c"]
    assert "abc".translate({ord("a"): "XX", ord("b"): ord("Y")}) == "XXYc"
    assert re.findall(r"\d+", "a1b22c333") == ["1", "22", "333"]
    assert re.findall(r"(\w)=(\d)", "a=1 b=2") == [("a", "1"), ("b", "2")]
    assert re.split(r"[,;]", "a,b;c") == ["a", "b", "c"]
    assert re.split(r"([,;])", "a,b;c") == ["a", ",", "b", ";", "c"]


test_list_steal_paths()

# --- 4. Single-pass dict.setdefault: 1 hash call, hit/miss/resize/GC/errors ---
class CountHash:
    def __init__(self, v):
        self.v = v
        self.hashes = 0

    def __hash__(self):
        self.hashes += 1
        return hash(self.v)

    def __eq__(self, other):
        return isinstance(other, CountHash) and self.v == other.v


def test_dict_setdefault():
    d = {}
    k1 = CountHash("alpha")
    r1 = d.setdefault(k1, 42)
    assert k1.hashes == 1, f"miss should hash once, got {k1.hashes}"
    assert r1 == 42 and d[k1] == 42

    k2 = CountHash("alpha")
    r2 = d.setdefault(k2, 99)
    assert k2.hashes == 1, f"hit should hash once, got {k2.hashes}"
    assert r2 == 42 and d[k1] == 42

    # Default None
    assert d.setdefault("missing") is None
    assert d["missing"] is None

    # Growth + GC tracking on container value
    d2 = {}
    assert not gc.is_tracked(d2)
    for i in range(50):
        v = d2.setdefault(f"k{i}", [i])
        assert v == [i]
    assert gc.is_tracked(d2)
    assert len(d2) == 50

    # Raising __hash__ / __eq__
    class BadEq:
        def __hash__(self):
            return 123

        def __eq__(self, other):
            raise RuntimeError("eq_boom")

    d3 = {BadEq(): 1}
    try:
        d3.setdefault(BadEq(), 2)
        assert False
    except RuntimeError as e:
        assert str(e) == "eq_boom"
    try:
        d3.setdefault([], 2)
        assert False
    except TypeError:
        pass


test_dict_setdefault()

# --- 5. STORE_NAME / STORE_GLOBAL overwrite (dict_set_steal_v) ---
_GLOBAL_SLOT = None


def test_store_global_and_name():
    global _GLOBAL_SLOT
    freed.clear()
    _GLOBAL_SLOT = Tracked("g1")
    _GLOBAL_SLOT = Tracked("g2")
    gc.collect()
    assert freed == ["g1"]
    _GLOBAL_SLOT = None
    gc.collect()
    assert set(freed) == {"g1", "g2"}

    freed.clear()
    ns = {"Tracked": Tracked}
    exec("x = Tracked('n1')\nx = Tracked('n2')\n", ns)
    gc.collect()
    assert freed == ["n1"]
    del ns
    gc.collect()
    assert set(freed) == {"n1", "n2"}


test_store_global_and_name()

# --- 6. Leak checks across error & duplicate paths ---
check_no_leak("BUILD_MAP mid-fail", lambda: {Tracked("a"): Tracked("b"), []: Tracked("c"), Tracked("d"): Tracked("e")})
check_no_leak("BUILD_MAP dup", lambda: {Tracked("k1", 1): Tracked("v1"), Tracked("k2", 1): Tracked("v2")})
check_no_leak("MAP_ADD fail", lambda: {(i if i < 2 else []): Tracked(i) for i in range(4)})
check_no_leak("BUILD_SET mid-fail", lambda: {Tracked("a"), [], Tracked("b")})
check_no_leak("SET_ADD fail", lambda: {Tracked(i) if i != 2 else [] for i in range(4)})
check_no_leak("SET_UPDATE fail", lambda: {*(Tracked(i) if i != 2 else [] for i in range(4))})
check_no_leak("set(gen) fail", lambda: set(Tracked(i) if i != 2 else [] for i in range(4)))
check_no_leak("frozenset(gen) fail", lambda: frozenset(Tracked(i) if i != 2 else [] for i in range(4)))
check_no_leak("dict.setdefault fail", lambda: {}.setdefault([], Tracked("d")))

print("OWNERSHIP_STEAL_OK")
