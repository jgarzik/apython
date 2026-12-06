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

# 4. Malformed UTF-8 bytes reaching str_new (e.g. via sys.argv) must agree
#    between len(s), indexing, and iteration across <16B and >=16B SSE2 paths.
def test_malformed_utf8_len_vs_iter():
    import subprocess
    import sys

    # Pass raw non-UTF-8 byte sequences directly via bash $'...' so the OS
    # delivers undecoded bytes in argv (not surrogate-escaped by subprocess).
    bash_args = [
        r"$'ab\x80\x80cd\xe2\x82'",
        r"$'\x80\x81\x82'",
        r"$'aaaaaaaaaaaaaaa\x80\x81\x82bbbbbbbbbbbbbbbb'",
        r"$'aaaaaaaaaaaaaaaa\xc3\xa9\x80\x80zzzzzzzzzzzzzzzzzzzz'",
        r"$'aaaaaaaaaaaaaa\xe2\x82\xac\x80zzzzzzzzzzzzzzzz'",
        r"$'aaaaaaaaaaaaa\xf0\x9f\x98\x80\x80zzzzzzzzzzzzzzzz'",
        r"$'\xf8\x80\x80\x80xxxxxxxxxxxxxxxxxxxx'",
        r"$'\xff\xfe\x80\xff\xfe\x80\xff\xfe\x80\xff\xfe\x80\xff\xfe\x80\xff\xfe\x80'",
    ]
    child = (
        "import sys\n"
        "for idx, s in enumerate(sys.argv[1:]):\n"
        "    chars = [c for c in s]\n"
        "    assert len(s) == len(chars), (idx, len(s), len(chars))\n"
        "    assert list(s) == chars, idx\n"
        "    ext = []\n"
        "    ext.extend(s)\n"
        "    assert ext == chars, idx\n"
        "    assert set(s) == set(chars), idx\n"
        "    if chars:\n"
        "        assert s[-1] == chars[-1], (idx, repr(s[-1]), repr(chars[-1]))\n"
        "        assert s[len(s) - 1] == chars[-1]\n"
        "        assert [s[i] for i in range(len(s))] == chars\n"
        "        assert [s[i:i+1] for i in range(len(s))] == chars\n"
        "print('child ok')\n"
    )
    cmd = 'exec "$1" -c "$2" ' + " ".join(bash_args)
    res = subprocess.run(
        ["/bin/bash", "-c", cmd, "_", sys.executable, child],
        capture_output=True,
        text=True,
    )
    assert res.returncode == 0 and res.stdout.strip() == "child ok", (
        res.returncode, res.stdout, res.stderr
    )
    # Also exercise >4080B valid multi-byte UTF-8 (psadbw 255-chunk flush path).
    long_u = ("é😀中a" * 600)
    assert len(long_u) == 2400 and sum(1 for _ in long_u) == 2400
    assert long_u[-1] == "a" and long_u[-2] == "中"
    print("malformed_utf8_len_vs_iter ok")

# 5. 1-byte str.count across >4080B SSE2 psadbw batch boundaries
def test_str_count_1byte_long():
    for n in (0, 1, 15, 16, 17, 255, 256, 4079, 4080, 4081, 4096, 9000):
        s = "a" * n
        assert s.count("a") == n
        assert s.count("b") == 0
    s2 = ("abacadaeaf" * 1000) + "a"
    assert s2.count("a") == 5001
    assert s2.count("a", 10, 5010) == 2500
    print("str_count_1byte_long ok")

# 6. int() GMP parse path shrinks 1..3 limb results cleanly
def test_int_str_shrink():
    for s in (
        "18446744073709551616",
        "-18446744073709551616",
        str((1 << 191) - 1),
        str(-(1 << 191)),
        str(1 << 260),
    ):
        v = int(s)
        assert v == eval(s) and str(v) == s
        assert (v + 1) - 1 == v
    print("int_str_shrink ok")

test_str_cursor_after_inplace_realloc(20, 16, 6, 5000)
test_set_update_ascii_str_eq_raises()
test_int_invalid_literal_msg()
test_malformed_utf8_len_vs_iter()
test_str_count_1byte_long()
test_int_str_shrink()
