# Test sys.monitoring and compiler conformance gaps:
# 1. try/except happy path has no spurious JUMP event (cold except blocks).
# 2. Loop back-edge JUMP_BACKWARD carries the preceding statement's line number.
# 3. Statically visible shadowing of `super` suppresses LOAD_SUPER_ATTR.
import dis
import sys
import types

E = sys.monitoring.events
TOOL = 4


def _has_load_super_attr(co):
    if any(i.opname == "LOAD_SUPER_ATTR" for i in dis.get_instructions(co)):
        return True
    return any(
        isinstance(c, types.CodeType) and _has_load_super_attr(c)
        for c in co.co_consts
    )


# 1. MonitoringEventsTest: try/except happy path emits no extra 'jump' event.
def just_pass():
    pass


def nested_call():
    just_pass()


def gather_events(func):
    events = []
    sys.monitoring.use_tool_id(TOOL, "test_mon_gaps")
    try:
        for ev, name in (
            (E.PY_START, "start"),
            (E.PY_RETURN, "return"),
            (E.JUMP, "jump"),
            (E.BRANCH, "branch"),
            (E.RAISE, "raise"),
            (E.EXCEPTION_HANDLED, "exception_handled"),
        ):
            sys.monitoring.register_callback(
                TOOL, ev, lambda *a, n=name: events.append(n)
            )

        def record_call(code, offset, obj, arg):
            if isinstance(obj, (types.FunctionType, types.MethodType)):
                events.append("py_call")
            else:
                events.append("c_call")

        sys.monitoring.register_callback(TOOL, E.CALL, record_call)
        mask = (
            E.PY_START
            | E.PY_RETURN
            | E.CALL
            | E.JUMP
            | E.BRANCH
            | E.RAISE
            | E.EXCEPTION_HANDLED
        )
        sys.monitoring.set_events(TOOL, mask)
        events = []
        try:
            func()
        except Exception:
            pass
        sys.monitoring.set_events(TOOL, 0)
        return events[:-1]
    finally:
        sys.monitoring.free_tool_id(TOOL)


print("just_pass:", gather_events(just_pass))
print("nested_call:", gather_events(nested_call))


# 2. Loop back-edges inside if/else inherit line numbers for JUMP monitoring.
def loop_func():
    x = 1
    for a in range(2):
        if a:
            x = 4
        else:
            x = 6
    return x


def record_loop_jumps():
    seen = []
    base = loop_func.__code__.co_firstlineno
    sys.monitoring.use_tool_id(TOOL, "test_loop_jumps")
    try:
        def on_jump(code, src, dst):
            if code is loop_func.__code__:
                lines = dict(
                    (i.offset, i.positions.lineno)
                    for i in dis.get_instructions(code)
                )
                sl = lines.get(src)
                dl = lines.get(dst)
                seen.append((
                    sl - base if sl is not None else None,
                    dl - base if dl is not None else None,
                ))

        sys.monitoring.register_callback(TOOL, E.JUMP, on_jump)
        sys.monitoring.set_events(TOOL, E.JUMP)
        loop_func()
        sys.monitoring.set_events(TOOL, 0)
    finally:
        sys.monitoring.free_tool_id(TOOL)
    return seen


print("loop_jumps:", record_loop_jumps())


# 3. LOAD_SUPER_ATTR suppressed when `super` is shadowed at module/local scope.
src_opt = """
x = 1
class A:
    def m(self):
        return 1
class B(A):
    def m(self):
        return super().m()
"""
src_shadow = """
super = super
class A:
    def m(self):
        return 1
class B(A):
    def m(self):
        return super().m()
"""
src_local_shadow = """
class A:
    def m(self):
        return 1
class B(A):
    def m(self):
        super = globals()['super']
        return super().m()
"""
print("super_opt:", _has_load_super_attr(compile(src_opt, "<t>", "exec")))
print("super_shadow:", _has_load_super_attr(compile(src_shadow, "<t>", "exec")))
print(
    "super_local_shadow:",
    _has_load_super_attr(compile(src_local_shadow, "<t>", "exec")),
)


# 4. Multi-line super(\n).x emits a line event on the attribute line, and
# non-optimized super().method(1) delivers arg0=1 (not self) to CALL.
def check_super_monitoring(src):
    ns = {}
    exec(compile(src, "<super_mon>", "exec"), ns, ns)
    f = ns["f"]
    base = ns["B"].method.__code__.co_firstlineno
    seen = []
    sys.monitoring.use_tool_id(TOOL, "test_super_mon")
    try:
        def on_line(code, line):
            if code.co_name == "method":
                seen.append(("line", line - base))

        def on_call(code, off, obj, arg):
            if getattr(obj, "__name__", "") == "method":
                seen.append(("call", type(arg).__name__, arg if isinstance(arg, int) else "obj"))

        sys.monitoring.register_callback(TOOL, E.LINE, on_line)
        sys.monitoring.register_callback(TOOL, E.CALL, on_call)
        sys.monitoring.set_events(TOOL, E.LINE | E.CALL)
        f()
        sys.monitoring.set_events(TOOL, 0)
    finally:
        sys.monitoring.free_tool_id(TOOL)
    return seen


print("multiline_super_attr:", check_super_monitoring("""
class A:
    x = 1
class B(A):
    def method(self):
        return super(
        ).x
b = B()
def f():
    return b.method()
"""))
print("nonopt_super_method:", check_super_monitoring("""
super = super
class A:
    def method(self, x):
        return x
class B(A):
    def method(self, x):
        return super().method(x)
b = B()
def f():
    return b.method(1)
"""))

