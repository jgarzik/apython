import sys


def test_int_all_12():
    vals = [-(1 << 62), -100, -1, 0, 1, 100, (1 << 62) - 1]
    out = []
    for a in vals:
        for b in vals:
            # S1 path: LOAD_FAST a, LOAD_FAST b -> COMPARE_OP + POP_JUMP_IF_FALSE
            c_lt_f = c_le_f = c_eq_f = c_ne_f = c_gt_f = c_ge_f = 0
            # S1 path: POP_JUMP_IF_TRUE (if not (a op b):)
            c_lt_t = c_le_t = c_eq_t = c_ne_t = c_gt_t = c_ge_t = 0
            for _ in range(4):
                if a < b:
                    c_lt_f += 1
                if a <= b:
                    c_le_f += 1
                if a == b:
                    c_eq_f += 1
                if a != b:
                    c_ne_f += 1
                if a > b:
                    c_gt_f += 1
                if a >= b:
                    c_ge_f += 1
                if not (a < b):
                    c_lt_t += 1
                if not (a <= b):
                    c_le_t += 1
                if not (a == b):
                    c_eq_t += 1
                if not (a != b):
                    c_ne_t += 1
                if not (a > b):
                    c_gt_t += 1
                if not (a >= b):
                    c_ge_t += 1
            out.append((
                c_lt_f, c_le_f, c_eq_f, c_ne_f, c_gt_f, c_ge_f,
                c_lt_t, c_le_t, c_eq_t, c_ne_t, c_gt_t, c_ge_t,
            ))
    return out


def _id(x):
    return x


def test_int_s0():
    # Force S0 before COMPARE_OP via CALL on right operand
    vals = [-5, 0, 5]
    out = []
    for a in vals:
        for b in vals:
            r = [0] * 12
            for _ in range(4):
                if a < _id(b): r[0] += 1
                if a <= _id(b): r[1] += 1
                if a == _id(b): r[2] += 1
                if a != _id(b): r[3] += 1
                if a > _id(b): r[4] += 1
                if a >= _id(b): r[5] += 1
                if not (a < _id(b)): r[6] += 1
                if not (a <= _id(b)): r[7] += 1
                if not (a == _id(b)): r[8] += 1
                if not (a != _id(b)): r[9] += 1
                if not (a > _id(b)): r[10] += 1
                if not (a >= _id(b)): r[11] += 1
            out.append(tuple(r))
    return out


def test_float_all_12():
    nan = float("nan")
    inf = float("inf")
    vals = [0.0, -0.0, 1.0, -1.0, 0.5, 2.0, inf, -inf, nan]
    out = []
    for a in vals:
        for b in vals:
            c_lt_f = c_le_f = c_eq_f = c_ne_f = c_gt_f = c_ge_f = 0
            c_lt_t = c_le_t = c_eq_t = c_ne_t = c_gt_t = c_ge_t = 0
            for _ in range(4):
                if a < b:
                    c_lt_f += 1
                if a <= b:
                    c_le_f += 1
                if a == b:
                    c_eq_f += 1
                if a != b:
                    c_ne_f += 1
                if a > b:
                    c_gt_f += 1
                if a >= b:
                    c_ge_f += 1
                if not (a < b):
                    c_lt_t += 1
                if not (a <= b):
                    c_le_t += 1
                if not (a == b):
                    c_eq_t += 1
                if not (a != b):
                    c_ne_t += 1
                if not (a > b):
                    c_gt_t += 1
                if not (a >= b):
                    c_ge_t += 1
            out.append((
                c_lt_f, c_le_f, c_eq_f, c_ne_f, c_gt_f, c_ge_f,
                c_lt_t, c_le_t, c_eq_t, c_ne_t, c_gt_t, c_ge_t,
            ))
    return out


def test_float_s0():
    nan = float("nan")
    vals = [-1.0, -0.0, 0.0, 1.0, nan]
    out = []
    for a in vals:
        for b in vals:
            r = [0] * 12
            for _ in range(4):
                if a < _id(b): r[0] += 1
                if a <= _id(b): r[1] += 1
                if a == _id(b): r[2] += 1
                if a != _id(b): r[3] += 1
                if a > _id(b): r[4] += 1
                if a >= _id(b): r[5] += 1
                if not (a < _id(b)): r[6] += 1
                if not (a <= _id(b)): r[7] += 1
                if not (a == _id(b)): r[8] += 1
                if not (a != _id(b)): r[9] += 1
                if not (a > _id(b)): r[10] += 1
                if not (a >= _id(b)): r[11] += 1
            out.append(tuple(r))
    return out


class CustomCmp:
    def __init__(self, v):
        self.v = v

    def __lt__(self, other):
        return self.v < (other.v if isinstance(other, CustomCmp) else other)

    def __eq__(self, other):
        return self.v == (other.v if isinstance(other, CustomCmp) else other)


def test_deopt_and_mixed():
    big = 1 << 100
    nan = float("nan")
    # Warm as int, then feed big int, float, bool, CustomCmp
    seq_int = [
        (1, 2), (2, 1), (2, 2),
        (big, big + 1), (big + 1, big), (big, big),
        (1, 1.5), (1.5, 1), (1, 1.0), (1, nan),
        (True, 1), (False, 1), (True, 0),
        (CustomCmp(1), CustomCmp(2)), (CustomCmp(2), CustomCmp(2)),
    ]
    out = []
    for a, b in seq_int:
        r = []
        if a < b: r.append("<")
        if a == b: r.append("==")
        if a != b: r.append("!=")
        if not (a < b): r.append("!<")
        if not (a == b): r.append("!==")
        if not (a != b): r.append("!!")
        out.append(tuple(r))

    # Warm as float, then feed int, big int, str-compatible/custom
    seq_flt = [
        (1.0, 2.0), (2.0, 1.0), (2.0, 2.0), (nan, 1.0),
        (1, 2), (2, 1), (big, big + 1),
        (1.0, 1), (1, 1.0),
        (CustomCmp(3), CustomCmp(2)), (CustomCmp(3), CustomCmp(3)),
    ]
    for a, b in seq_flt:
        r = []
        if a < b: r.append("<")
        if a == b: r.append("==")
        if a != b: r.append("!=")
        if not (a < b): r.append("!<")
        if not (a == b): r.append("!==")
        if not (a != b): r.append("!!")
        out.append(tuple(r))

    # Compound boolean short-circuit (exercises POP_JUMP_IF_TRUE & FALSE)
    comp = []
    for a, b, c, d in [(1, 2, 3, 2), (2, 1, 3, 2), (1.0, 2.0, nan, 1.0), (nan, 1.0, 2.0, 2.0)]:
        comp.append((
            (a < b and c >= d),
            (a < b or c == d),
            (a != b and c != d),
            (a == b or c <= d),
        ))
    out.append(tuple(comp))
    return out


def test_trace_unfuse():
    events = []

    def tracer(frame, event, arg):
        if event == "line":
            events.append(frame.f_lineno)
        return tracer

    def work(n, enable_trace):
        s = 0
        f = 0.0
        for i in range(n):
            if enable_trace and i == 3:
                sys.settrace(tracer)
            if i < 5:
                s += 1
            if not (i >= 4):
                s += 10
            if f < 2.5:
                s += 100
            if not (f == 1.0):
                s += 1000
            f += 1.0
        sys.settrace(None)
        return s

    # Warm up without trace so sites specialize
    r1 = work(6, False)
    # Run again enabling trace mid-loop so eval_hook_thunk must un-fuse
    r2 = work(6, True)
    return (r1, r2, len(events) > 0)


print("int_12:", hash(tuple(test_int_all_12())), len(test_int_all_12()))
print("int_s0:", test_int_s0())
print("float_12:", hash(tuple(test_float_all_12())), len(test_float_all_12()))
print("float_s0:", test_float_s0())
print("deopt:", test_deopt_and_mixed())
print("trace:", test_trace_unfuse())
