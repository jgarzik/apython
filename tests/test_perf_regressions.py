# Regression tests for edge cases in container/text/number fast paths.

# 1. Non-ASCII str cursor cache invalidation when INPLACE_ADD_UNICODE reallocs
#    and moves a live PyStrObject to a new address, freeing the old address.
def test_str_cursor_after_inplace_realloc(n, m, k, big):
    for _ in range(50):
        s = "é" * n                 # 40 bytes, 20 cps -> s[15] at byte_off 30
        assert s[15] == "é"
        s += "x" * big              # triggers ap_realloc move/free of old addr
        t = ("a" * m) + ("😀" * k)  # 40 bytes, 22 cps -> may reuse old addr
        assert t[15] == "a", repr(t[15])
        assert t[16] == "😀", repr(t[16])
    print("str_cursor_realloc ok")

# 2. set.update(ascii_str) must propagate exceptions raised by __eq__ on a
#    colliding existing element rather than swallowing them.
def test_set_update_ascii_str_eq_raises():
    class Boom:
        def __hash__(self):
            return hash("a")
        def __eq__(self, other):
            raise ValueError("boom")

    s = {Boom()}
    caught = False
    after_update = False
    try:
        s.update("ab")
        after_update = True
    except ValueError as e:
        caught = (str(e) == "boom")
    assert caught and not after_update, (caught, after_update)
    print("set_update_ascii_eq_raises ok")

# 3. int() invalid literal error formatting (exercises >32B ap_memcpy tail)
def test_int_invalid_literal_msg():
    try:
        int("xyz")
    except ValueError as e:
        assert str(e) == "invalid literal for int() with base 10: 'xyz'", repr(str(e))
    print("int_invalid_literal_msg ok")

test_str_cursor_after_inplace_realloc(20, 16, 6, 5000)
test_set_update_ascii_str_eq_raises()
test_int_invalid_literal_msg()
