"""Differential tests for builtin print() over native TextIOWrapper & StringIO."""
import io
import os
import sys
import tempfile

# 1. Mixed built-in types on StringIO (including ints across 48-bit boundary, Unicode, large chunks)
sio = io.StringIO()
print(0, 1, -1, 42, -9876543210, 2**46, -(2**46), 2**100, -(2**100), file=sio)
print(None, True, False, 3.5, -0.0, "ascii", "héllo", "日本語😀", "", file=sio)
print("a" * 5000, "b" * 10, sep="—", end="!\n", file=sio)
print("x", "y", sep="S" * 4200, end="E" * 4200, file=sio)
print(file=sio)
print("sio_tell:", sio.tell(), "sio_len:", len(sio.getvalue()))
print("sio_lines:", [len(line) for line in sio.getvalue().splitlines(True)])
print("sio_head:", repr(sio.getvalue()[:140]))

# 2. Unicode tell() accuracy on StringIO (verifies PR_NCHARS codepoint accounting)
sio2 = io.StringIO()
print("αβγ", "😀🎉", sep="—", end="!\n", file=sio2)
print("sio2_val:", repr(sio2.getvalue()), "tell:", sio2.tell(), "len:", len(sio2.getvalue()))

# 3. StringIO newline translation modes
for nl in (None, "", "\n", "\r", "\r\n"):
    s = io.StringIO(newline=nl)
    print("a", "b\nc", file=s)
    print("sio_nl:", repr(nl), repr(s.getvalue()), "newlines:", repr(s.newlines))

# 4. Side-effecting __str__ on StringIO: observes prior args and writes mid-print
sio3 = io.StringIO()


class SideEffect:
    def __init__(self, sink):
        self.sink = sink

    def __str__(self):
        before = self.sink.getvalue()
        self.sink.write(f"[seen={before!r}]")
        return "AFTER"


print(10, "hi", SideEffect(sio3), 20, file=sio3)
print("side_effect_sio:", repr(sio3.getvalue()))

# 5. Side-effecting __str__ that shadows f.write mid-print on TextIOWrapper and StringIO
calls = []
sio4 = io.StringIO()
orig_write = sio4.write


class ShadowMidPrint:
    def __init__(self, sink):
        self.sink = sink

    def __str__(self):
        def logged(s):
            calls.append(s)
            return orig_write(s)
        self.sink.write = logged
        return "PATCHED"


print(1, "pre", ShadowMidPrint(sio4), 2, "post", file=sio4)
print("shadow_mid_sio:", repr(sio4.getvalue()), "calls:", calls)

# 6. Pre-shadowed f.write on TextIOWrapper (including with .mode in __dict__) and StringIO
with tempfile.TemporaryDirectory() as td:
    p = os.path.join(td, "shadow.txt")
    with open(p, "w", encoding="utf-8") as f:
        print(1, "a", file=f)  # warm dk_version cache
        tw_calls = []
        tw_orig = f.write
        f.write = lambda s: (tw_calls.append(s), tw_orig(s))[1]
        print(2, "b", file=f)
        print("tw_shadow_calls:", tw_calls)
    with open(p, "r", encoding="utf-8") as f:
        print("tw_shadow_content:", repr(f.read()))

    # 7. TextIOWrapper mid-print __str__ shadowing f.write and raising mid-print
    p2 = os.path.join(td, "raise.txt")
    with open(p2, "w", encoding="utf-8") as f:
        class Boom:
            def __str__(self):
                raise RuntimeError("boom-str")

        try:
            print(123, "before", Boom(), "after", file=f)
        except RuntimeError as e:
            print("caught:", e)
    with open(p2, "r", encoding="utf-8") as f:
        print("raise_content:", repr(f.read()))

    # 8. TextIOWrapper with custom newline, encoding, errors, flush=True, closed file
    p3 = os.path.join(td, "crlf.txt")
    with open(p3, "w", encoding="latin-1", errors="replace", newline="\r\n") as f:
        print("hé", "😀", 7, True, None, file=f, flush=True)
    with open(p3, "rb") as f:
        print("crlf_latin1:", repr(f.read()))

    # Closed file with empty end="" must still raise ValueError
    closed_f = open(p3, "w", encoding="utf-8")
    closed_f.close()
    for args, kw in [((), {"file": closed_f, "end": ""}), (("x",), {"file": closed_f})]:
        try:
            print(*args, **kw)
            print("closed_tw: NO ERROR")
        except ValueError:
            print("closed_tw: ValueError")

# 9. Subclasses of StringIO and TextIOWrapper receive strict per-item write() calls
class SubStringIO(io.StringIO):
    def __init__(self):
        super().__init__()
        self.log = []

    def write(self, s):
        self.log.append(s)
        return super().write(s)


sub_sio = SubStringIO()
print(1, "two", None, file=sub_sio)
print("sub_sio:", sub_sio.log, repr(sub_sio.getvalue()))


class SubTextIO(io.TextIOWrapper):
    def __init__(self, buf):
        super().__init__(buf, encoding="utf-8")
        self.log = []

    def write(self, s):
        self.log.append(s)
        return super().write(s)


sub_buf = io.BytesIO()
sub_tw = SubTextIO(sub_buf)
print(1, "two", False, file=sub_tw)
sub_tw.flush()
print("sub_tw:", sub_tw.log, repr(sub_buf.getvalue()))

# 10. Custom buffer under exact TextIOWrapper with line_buffering=True / write_through=True
class RecordingRaw(io.RawIOBase):
    def __init__(self):
        self.chunks = []

    def writable(self):
        return True

    def write(self, b):
        self.chunks.append(bytes(b))
        return len(b)


rec_lb = RecordingRaw()
tw_lb = io.TextIOWrapper(rec_lb, encoding="utf-8", line_buffering=True)
print("line1\npart", "line2", file=tw_lb)
print("lb_chunks:", rec_lb.chunks)

rec_wt = RecordingRaw()
tw_wt = io.TextIOWrapper(rec_wt, encoding="utf-8", write_through=True)
print(1, "two", file=tw_wt)
print("wt_chunks:", rec_wt.chunks)

# 11. str and int subclasses must NOT bypass custom __str__
class CustomStr(str):
    def __str__(self):
        return "CUSTOM_STR:" + super().__str__()


class CustomInt(int):
    def __str__(self):
        return "CUSTOM_INT:" + super().__str__()


sio5 = io.StringIO()
print(CustomStr("a"), CustomInt(5), file=sio5)
print("subclasses:", repr(sio5.getvalue()))

# 12. Redirected sys.stdout to StringIO and None
old_out = sys.stdout
cap = io.StringIO()
try:
    sys.stdout = cap
    print("captured", 1, 2, 3)
    sys.stdout = None
    print("dropped", 4, 5, 6)
finally:
    sys.stdout = old_out
print("redirected:", repr(cap.getvalue()))
