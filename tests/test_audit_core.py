"""Core PEP 578 sys.audit conformance tests (builtins, sys, code, function, object, import, cpython.run_*)."""

import io
import os
import subprocess
import sys
import tempfile
import types


events = []
block_event = None


def hook(event, args):
    if block_event is not None and event == block_event:
        raise RuntimeError(f"blocked:{event}")
    events.append((event, args))


sys.addaudithook(hook)


def clear():
    events.clear()


def expect_blocked(ev_name, fn):
    global block_event
    block_event = ev_name
    try:
        try:
            fn()
            assert False, f"expected RuntimeError for {ev_name}"
        except RuntimeError as exc:
            assert str(exc) == f"blocked:{ev_name}", str(exc)
    finally:
        block_event = None


# 1. builtins.id
clear()
obj = object()
oid = id(obj)
id_evs = [a for e, a in events if e == "builtins.id"]
assert id_evs == [(oid,)], id_evs
expect_blocked("builtins.id", lambda: id(obj))
print("id ok")


# 2. builtins.input
old_in, old_out = sys.stdin, sys.stdout
sys.stdin = io.StringIO("line1\nline2\n")
sys.stdout = io.StringIO()
try:
    clear()
    r1 = input(123)
    r2 = input()
    inp_evs = [a for e, a in events if e == "builtins.input"]
    assert (r1, r2) == ("line1", "line2")
    assert inp_evs == [(123,), (None,)], inp_evs
    expect_blocked("builtins.input", lambda: input("p"))
finally:
    sys.stdin, sys.stdout = old_in, old_out
print("input ok")


# 3. sys.settrace / sys.setprofile / sys._current_frames / sys._current_exceptions
clear()
sys.settrace(None)
sys.setprofile(None)
sys._current_frames()
sys._current_exceptions()
sys_evs = [
    (e, a)
    for e, a in events
    if e
    in (
        "sys.settrace",
        "sys.setprofile",
        "sys._current_frames",
        "sys._current_exceptions",
    )
]
assert sys_evs == [
    ("sys.settrace", ()),
    ("sys.setprofile", ()),
    ("sys._current_frames", ()),
    ("sys._current_exceptions", ()),
], sys_evs
expect_blocked("sys.settrace", lambda: sys.settrace(lambda f, e, a: None))
assert sys.gettrace() is None
expect_blocked("sys.setprofile", lambda: sys.setprofile(lambda f, e, a: None))
assert sys.getprofile() is None
expect_blocked("sys._current_frames", sys._current_frames)
expect_blocked("sys._current_exceptions", sys._current_exceptions)
print("sys core ok")


# 4. sys.set_asyncgen_hooks
old_hooks = sys.get_asyncgen_hooks()
try:
    clear()
    sys.set_asyncgen_hooks()
    sys.set_asyncgen_hooks(firstiter=None)
    sys.set_asyncgen_hooks(finalizer=None)
    sys.set_asyncgen_hooks(firstiter=None, finalizer=None)
    ag_evs = [
        (e, a) for e, a in events if e.startswith("sys.set_asyncgen_hook_")
    ]
    assert ag_evs == [
        ("sys.set_asyncgen_hook_firstiter", ()),
        ("sys.set_asyncgen_hook_finalizer", ()),
        ("sys.set_asyncgen_hook_finalizer", ()),
        ("sys.set_asyncgen_hook_firstiter", ()),
    ], ag_evs
    sentinel = lambda g: None
    expect_blocked(
        "sys.set_asyncgen_hook_firstiter",
        lambda: sys.set_asyncgen_hooks(firstiter=sentinel),
    )
    assert sys.get_asyncgen_hooks().firstiter is None
    expect_blocked(
        "sys.set_asyncgen_hook_finalizer",
        lambda: sys.set_asyncgen_hooks(finalizer=sentinel),
    )
    assert sys.get_asyncgen_hooks().finalizer is None
finally:
    sys.set_asyncgen_hooks(*old_hooks)
print("asyncgen hooks ok")


# 5. code.__new__ and function.__new__
def sample_fn(a=1, *, b=2):
    return a + b


clear()
co = sample_fn.__code__
co2 = co.replace(co_code=b"\x97\x00y\x01", co_name="replaced_fn")
co3 = types.CodeType(
    1, 0, 0, 1, 2, 3, b"\x97\x00y\x01", (None,), (), ("x",), "<t>", "ct_fn", "ct_fn", 1, b"", b""
)
fn2 = types.FunctionType(co3, {})
cf_evs = [
    (e, a) for e, a in events if e in ("code.__new__", "function.__new__")
]
assert len(cf_evs) == 3, cf_evs
assert cf_evs[0][0] == "code.__new__"
assert cf_evs[0][1][0] == b"\x97\x00y\x01"
assert cf_evs[0][1][2] == "replaced_fn"
assert len(cf_evs[0][1]) == 9
assert cf_evs[1] == (
    "code.__new__",
    (b"\x97\x00y\x01", "<t>", "ct_fn", 1, 0, 0, 1, 2, 3),
), cf_evs[1]
assert cf_evs[2] == ("function.__new__", (co3,)), cf_evs[2]
expect_blocked("code.__new__", lambda: co.replace(co_name="blocked"))
expect_blocked(
    "code.__new__",
    lambda: types.CodeType(
        0, 0, 0, 0, 1, 0, b"", (None,), (), (), "<t>", "x", "x", 1, b"", b""
    ),
)
expect_blocked("function.__new__", lambda: types.FunctionType(co3, {}))
print("code/func new ok")


# 6. object.__getattr__ / __setattr__ / __delattr__
def g_fn():
    yield 1


async def c_fn():
    return 1


async def ag_fn():
    yield 1


gen = g_fn()
cor = c_fn()
ag = ag_fn()

try:
    1 / 0
except ZeroDivisionError as exc:
    tb = exc.__traceback__

clear()
_ = sample_fn.__code__
_ = sample_fn.__defaults__
_ = sample_fn.__kwdefaults__
_ = gen.gi_code
_ = gen.gi_frame
_ = cor.cr_code
_ = cor.cr_frame
_ = ag.ag_code
_ = ag.ag_frame
fr = tb.tb_frame
_ = fr.f_code
cor.close()

ga_evs = [
    (type(a[0]).__name__, a[1])
    for e, a in events
    if e == "object.__getattr__"
]
assert ga_evs == [
    ("function", "__code__"),
    ("function", "__defaults__"),
    ("function", "__kwdefaults__"),
    ("generator", "gi_code"),
    ("generator", "gi_frame"),
    ("coroutine", "cr_code"),
    ("coroutine", "cr_frame"),
    ("async_generator", "ag_code"),
    ("async_generator", "ag_frame"),
    ("traceback", "tb_frame"),
    ("frame", "f_code"),
], ga_evs

expect_blocked("object.__getattr__", lambda: sample_fn.__code__)
expect_blocked("object.__getattr__", lambda: gen.gi_code)
expect_blocked("object.__getattr__", lambda: gen.gi_frame)
expect_blocked("object.__getattr__", lambda: tb.tb_frame)
expect_blocked("object.__getattr__", lambda: fr.f_code)

# Function setattr / delattr
def target_fn(a=1, *, b=2):
    return a + b


def other_fn(a=3, *, b=4):
    return a * b


clear()
target_fn.__code__ = other_fn.__code__
target_fn.__defaults__ = (10,)
target_fn.__defaults__ = None
del target_fn.__defaults__
target_fn.__kwdefaults__ = {"b": 20}
target_fn.__kwdefaults__ = None
del target_fn.__kwdefaults__

fmod_evs = [
    (e, type(a[0]).__name__, a[1], a[2] if len(a) > 2 else None)
    for e, a in events
    if e in ("object.__setattr__", "object.__delattr__")
]
assert fmod_evs == [
    ("object.__setattr__", "function", "__code__", other_fn.__code__),
    ("object.__setattr__", "function", "__defaults__", (10,)),
    ("object.__delattr__", "function", "__defaults__", None),
    ("object.__delattr__", "function", "__defaults__", None),
    ("object.__setattr__", "function", "__kwdefaults__", {"b": 20}),
    ("object.__delattr__", "function", "__kwdefaults__", None),
    ("object.__delattr__", "function", "__kwdefaults__", None),
], fmod_evs

expect_blocked("object.__setattr__", lambda: setattr(target_fn, "__defaults__", (99,)))
assert target_fn.__defaults__ is None
expect_blocked("object.__delattr__", lambda: delattr(target_fn, "__defaults__"))

# Type setattr
class ClsBase:
    pass


class ClsA(ClsBase):
    pass


class ClsB:
    pass


clear()
ClsA.__name__ = "ClsA2"
ClsA.__qualname__ = "QClsA2"
ClsA.__module__ = "mod_x"
ClsA.__doc__ = "doc_x"
ClsA.__type_params__ = ()
ClsA.__bases__ = (ClsB,)

tmod_evs = [
    (a[0] is ClsA, a[1], a[2])
    for e, a in events
    if e == "object.__setattr__"
]
assert tmod_evs == [
    (True, "__name__", "ClsA2"),
    (True, "__qualname__", "QClsA2"),
    (True, "__module__", "mod_x"),
    (True, "__doc__", "doc_x"),
    (True, "__type_params__", ()),
    (True, "__bases__", (ClsB,)),
], tmod_evs
expect_blocked("object.__setattr__", lambda: setattr(ClsA, "__qualname__", "nope"))
assert ClsA.__qualname__ == "QClsA2"
expect_blocked("object.__setattr__", lambda: setattr(ClsA, "__module__", "nope"))
assert ClsA.__module__ == "mod_x"
print("object attrs ok")


# 7. import
with tempfile.TemporaryDirectory() as tmpdir:
    mod_path = os.path.join(tmpdir, "_audit_dummy_mod_p4.py")
    with open(mod_path, "w") as f:
        f.write("VAL = 7\n")
    sys.path.insert(0, tmpdir)
    try:
        clear()
        import _audit_dummy_mod_p4
        imp_evs = [a for e, a in events if e == "import" and a[0] == "_audit_dummy_mod_p4"]
        assert len(imp_evs) == 1, imp_evs
        assert imp_evs[0][0] == "_audit_dummy_mod_p4"
        assert imp_evs[0][1] is None
        assert imp_evs[0][2] is sys.path
        assert imp_evs[0][3] is sys.meta_path
        assert imp_evs[0][4] is sys.path_hooks

        # Cached re-import must NOT emit "import"
        clear()
        import _audit_dummy_mod_p4 as _again
        imp_evs2 = [a for e, a in events if e == "import" and a[0] == "_audit_dummy_mod_p4"]
        assert imp_evs2 == [], imp_evs2

        # Blocking import raises before loading
        mod2_path = os.path.join(tmpdir, "_audit_blocked_mod_p4.py")
        with open(mod2_path, "w") as f:
            f.write("VAL = 8\n")
        expect_blocked("import", lambda: __import__("_audit_blocked_mod_p4"))
        assert "_audit_blocked_mod_p4" not in sys.modules
    finally:
        sys.path.remove(tmpdir)
        sys.modules.pop("_audit_dummy_mod_p4", None)
print("import ok")


# 8. cpython.run_command / run_file / run_module / run_stdin
with tempfile.TemporaryDirectory() as tmpdir:
    sc = os.path.join(tmpdir, "sitecustomize.py")
    with open(sc, "w") as f:
        f.write(
            "import sys\n"
            "sys.addaudithook(lambda e, a: print('RUN_EV:', e, repr(a)) "
            "if e.startswith('cpython.run_') else None)\n"
        )
    env = dict(os.environ, PYTHONPATH=tmpdir)

    def run_sub(args, inp=None):
        r = subprocess.run(
            [sys.executable] + args,
            env=env,
            input=inp,
            text=True,
            capture_output=True,
            check=True,
        )
        return [l for l in r.stdout.splitlines() if l.startswith("RUN_EV:")]

    assert run_sub(["-c", "x = 1"]) == ["RUN_EV: cpython.run_command ('x = 1\\n',)"]
    assert run_sub([], inp="x = 1\n") == ["RUN_EV: cpython.run_stdin ()"]

    scr = os.path.join(tmpdir, "script.py")
    with open(scr, "w") as f:
        f.write("x = 1\n")
    assert run_sub([scr]) == [f"RUN_EV: cpython.run_file ({scr!r},)"]

    mod = os.path.join(tmpdir, "runmod_p4.py")
    with open(mod, "w") as f:
        f.write("x = 1\n")
    assert run_sub(["-m", "runmod_p4"]) == ["RUN_EV: cpython.run_module ('runmod_p4',)"]

    pkg = os.path.join(tmpdir, "runpkg_p4")
    os.mkdir(pkg)
    with open(os.path.join(pkg, "__main__.py"), "w") as f:
        f.write("x = 1\n")
    assert run_sub([pkg]) == ["RUN_EV: cpython.run_module ('__main__',)"]

print("cpython.run_* ok")
print("ALL OK")
