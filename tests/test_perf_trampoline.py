"""-X perf and sys.activate_stack_trampoline(): the map file perf reads.

The map is CPython's: "ADDRESS SIZE py::QUALNAME:FILENAME" for each code object
that ran while the trampolines were on.
"""
import os
import subprocess
import sys
import tempfile

PROGRAM = """
import sys, threading, os

def off():
    return 1

def leaf(n):
    return n + 1

class C:
    def __init__(self):
        self.x = leaf(1)

    @property
    def p(self):
        return leaf(self.x)

    @p.setter
    def p(self, value):
        self.x = value

    def method(self):
        raise ValueError("raised")

    def __call__(self):
        return self.p

def gen():
    for i in range(3):
        yield leaf(i)

async def coro():
    return leaf(5)

def deep(n):
    return 0 if n == 0 else 1 + deep(n - 1)

def endless():
    return endless() + 1

def in_thread():
    results.append(leaf(10))

def run():
    c = C()
    c.p = 7
    out = [c.x, c.p, c(), [g for g in gen()], sum(map(leaf, range(3))), deep(200)]
    try:
        coro().send(None)
    except StopIteration as e:
        out.append(e.value)
    for call in c.method, endless:
        try:
            call()
        except (ValueError, RecursionError) as e:
            out.append(str(e))
    t = threading.Thread(target=in_thread)
    t.start()
    t.join()
    out.append(results)
    return out

results = []
for i in range(5):
    off()
    leaf(i)
"""

API = PROGRAM + """
print(sys.is_stack_trampoline_active())
print(sys.activate_stack_trampoline("perf"), sys.is_stack_trampoline_active())
print(run())
seen = []
sys.settrace(lambda f, e, a: seen.append((e, f.f_code.co_name)))
leaf(1)
sys.settrace(None)
print(seen, sys.is_stack_trampoline_active())
sys.activate_stack_trampoline("perf")
run()
print(sys.deactivate_stack_trampoline(), sys.is_stack_trampoline_active())
off()
"""

FORK = PROGRAM + """
def child_only():
    return leaf(1)

pid = os.fork()
if not pid:
    child_only()
    print("child", os.getpid(), flush=True)
    os._exit(0)
os.waitpid(pid, 0)
print(run())
"""


def names(pid, script):
    path = "/tmp/perf-%d.map" % pid
    if not os.path.exists(path):
        return None
    found = set()
    addresses = set()
    with open(path) as f:
        for line in f:
            address, size, name = line.rstrip("\n").split(" ", 2)
            assert int(address, 16) and int(size, 16) and not address.startswith("0x")
            addresses.add(address)
            assert name.startswith("py::"), name
            if name.endswith(":" + script):
                found.add(name[4:-len(script) - 1])
    assert len(addresses) > 1
    os.unlink(path)
    return sorted(found)


with tempfile.TemporaryDirectory() as d:
    script = os.path.join(d, "program.py")
    for text, options, env in (
            (API, (), {}),
            (PROGRAM + "print(run())\n", ("-X", "perf"), {}),
            (PROGRAM + "print(run())\n", (), {"PYTHONPERFSUPPORT": "1"}),
            (PROGRAM + "print(run())\n", (), {"PYTHONPERFSUPPORT": "0"}),
            (PROGRAM + "print(run())\n", ("-E",), {"PYTHONPERFSUPPORT": "1"}),
            (FORK, ("-X", "perf"), {})):
        with open(script, "w") as f:
            f.write(text)
        p = subprocess.Popen([sys.executable, *options, script], text=True,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                             env={**os.environ, **env})
        out = p.communicate(timeout=60)[0]
        pids = [p.pid]
        for line in out.splitlines():
            if line.startswith("child "):
                pids.append(int(line.split()[1]))
            else:
                print(line)
        print(p.returncode, *(names(pid, script) for pid in pids), sep="\n")

for args in (), ("perf", 1), (1,), ("x",), ("",):
    try:
        sys.activate_stack_trampoline(*args)
    except (TypeError, ValueError) as e:
        print(type(e).__name__, e)
print(sys.is_stack_trampoline_active())
