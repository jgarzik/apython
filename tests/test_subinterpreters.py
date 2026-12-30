# Differential tests for _xxsubinterpreters and _xxinterpchannels.
import _xxsubinterpreters as xi
import _xxinterpchannels as xc
import os
import threading

main = xi.get_main()
print("main:", int(main), main == xi.get_current(), xi.is_running(main))

# Create, list, run, persist globals, destroy.
i1 = xi.create()
i2 = xi.create(isolated=False)
print("list:", [int(x) for x in xi.list_all()])
print("isolated_flag_check:", xi.is_running(i1), xi.is_running(i2))

# Shareability checks matching CPython 3.12.
for label, v in [
    ("none", None),
    ("int", 42),
    ("bigint", 2**100),
    ("bool", True),
    ("float", 1.5),
    ("str", "abc"),
    ("bytes", b"xyz"),
    ("tuple", (1, 2)),
    ("interpid", main),
]:
    print("shareable", label, xi.is_shareable(v))

# Persistent globals and shared dict copy semantics.
xi.run_string(i1, "x = 10; y = s", shared={"s": b"hello"})
cid = xc.create()
xi.run_string(
    i1,
    "import _xxinterpchannels as c; c.send(ch, x + 5); c.send(ch, y)",
    shared={"ch": cid.send},
)
print("recv1:", xc.recv(cid))
got_bytes = xc.recv(cid)
print("recv2:", got_bytes, type(got_bytes).__name__)

# Non-blocking recv on empty channel + default.
try:
    xc.recv(cid)
except xc.ChannelEmptyError as e:
    print("empty:", str(e))
sentinel = object()
print("default_ok:", xc.recv(cid, sentinel) is sentinel)

# Copy-on-transfer identity check.
orig = b"spam"
xc.send(cid, orig)
copied = xc.recv(cid)
print("copy_distinct:", copied == orig, copied is not orig)

# Isolated vs non-isolated restrictions (fork, exec, daemon thread).
for label, interp in [("iso", i1), ("noniso", i2)]:
    try:
        xi.run_string(
            interp,
            "import threading\n"
            "t = threading.Thread(target=lambda: None, daemon=True)\n"
            "t.start(); t.join()\n",
        )
        print(label, "daemon: ok")
    except xi.RunFailedError as e:
        print(label, "daemon:", str(e).split(":")[0])

try:
    xi.run_string(i1, "import os; os.fork()")
except xi.RunFailedError as e:
    print("iso fork:", str(e).split(":")[0])

try:
    xi.run_string(i1, "import os, sys; os.execl(sys.executable)")
except xi.RunFailedError as e:
    print("iso exec:", str(e).split(":")[0])

# RunFailedError formatting.
try:
    xi.run_string(i1, 'raise ValueError("boom")')
except xi.RunFailedError as e:
    print("run_failed:", str(e))

# Concurrent subinterpreters exchanging data over a channel.
ch2 = xc.create()
def worker():
    xi.run_string(
        i2,
        "import _xxinterpchannels as c\n"
        "for k in range(5):\n"
        "    c.send(ch, k * k)\n",
        shared={"ch": ch2.send},
    )

t = threading.Thread(target=worker)
t.start()
t.join()
vals = []
while True:
    v = xc.recv(ch2, None)
    if v is None:
        break
    vals.append(v)
print("concurrent:", vals)

# Close send end while non-empty, drain remaining items, then closed.
ch3 = xc.create()
xc.send(ch3, b"one")
xc.send(ch3, b"two")
xc.close(ch3, send=True)
try:
    xc.send(ch3, b"three")
except xc.ChannelClosedError:
    print("send_after_close: closed")
print("drain:", xc.recv(ch3), xc.recv(ch3))
try:
    xc.recv(ch3)
except xc.ChannelClosedError:
    print("recv_after_drain: closed")

# Destroying sending interpreter drops its queued items and closes channel.
ch4 = xc.create()
i3 = xi.create()
xi.run_string(
    i3,
    "import _xxinterpchannels as c; c.send(ch, b'dropme')",
    shared={"ch": ch4.send},
)
print("before_destroy_senders:", [int(x) for x in xc.list_interpreters(ch4, send=True)])
xi.destroy(i3)
try:
    xc.recv(ch4)
except xc.ChannelClosedError:
    print("after_destroy_sender: closed")

# Clean up remaining interpreters and channels.
xc.destroy(cid)
xc.destroy(ch2)
xc.destroy(ch3)
xc.destroy(ch4)
xi.destroy(i1)
xi.destroy(i2)
print("final_list:", [int(x) for x in xi.list_all()])
