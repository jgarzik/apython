# Regression tests for Python function keyword/posonly/multiple-value errors

class A:
    def method_two_args(self, x, y):
        pass

    @staticmethod
    def positional_only(arg, /):
        pass

# 1. Multiple values for argument
try:
    A().method_two_args("x", "y", x="oops")
    assert False, "expected TypeError"
except TypeError as e:
    assert str(e) == "A.method_two_args() got multiple values for argument 'x'", str(e)

# 2. Positional-only arguments passed as keyword arguments (parameter order & precedence)
try:
    A.positional_only(arg="x")
    assert False, "expected TypeError"
except TypeError as e:
    assert str(e) == "A.positional_only() got some positional-only arguments passed as keyword arguments: 'arg'", str(e)

def global_pos_only(a, b, /):
    pass

for kw, expected in (
    ({"b": 1, "a": 2}, "'a, b'"),
    ({"bogus": 1, "a": 2}, "'a'"),
    ({"a": 2, "bogus": 1}, "'a'"),
):
    try:
        global_pos_only(**kw)
        assert False
    except TypeError as e:
        assert str(e) == f"global_pos_only() got some positional-only arguments passed as keyword arguments: {expected}", str(e)

# 3. Long qualname (>80 chars) must not truncate in missing/unexpected/posonly errors
class VeryLongOuterContainerClassNameForTestingQualnameTruncation:
    def very_long_enclosing_method_name_exceeding_eighty_characters_total(self):
        def inner_fn(a, /, b):
            return (a, b)
        return inner_fn

fn = VeryLongOuterContainerClassNameForTestingQualnameTruncation().very_long_enclosing_method_name_exceeding_eighty_characters_total()
try:
    fn(1)
    assert False
except TypeError as e:
    assert "inner_fn() missing 1 required positional argument: 'b'" in str(e), str(e)

try:
    fn(1, 2, a=3)
    assert False
except TypeError as e:
    assert "inner_fn() got some positional-only arguments passed as keyword arguments: 'a'" in str(e), str(e)

print("OK")
