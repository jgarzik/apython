# Regression tests for os.dup() PEP 446 non-inheritable default and
# os.dup2(fd, fd2, inheritable=True) positional/keyword argument support.
import os

r, w = os.pipe()
try:
    d1 = os.dup(r)
    assert os.get_inheritable(d1) is False

    # Default inheritable=True
    d2 = os.dup2(r, d1 + 10)
    assert d2 == d1 + 10
    assert os.get_inheritable(d2) is True

    # Keyword inheritable=False
    d3 = os.dup2(r, d1 + 11, inheritable=False)
    assert d3 == d1 + 11
    assert os.get_inheritable(d3) is False

    # Positional inheritable=False / True
    d4 = os.dup2(r, d1 + 12, False)
    assert d4 == d1 + 12
    assert os.get_inheritable(d4) is False

    d5 = os.dup2(r, d1 + 12, True)
    assert d5 == d1 + 12
    assert os.get_inheritable(d5) is True

    # Same fd with inheritable=True preserves existing flag
    d6 = os.dup2(d3, d3, inheritable=True)
    assert d6 == d3
    assert os.get_inheritable(d6) is False

    # Same fd with inheritable=False raises EINVAL (dup3 behavior)
    try:
        os.dup2(d2, d2, inheritable=False)
        assert False, "expected OSError(EINVAL)"
    except OSError as e:
        assert e.errno == 22

    # Unknown keyword raises TypeError
    try:
        os.dup2(r, d1 + 13, bogus=1)
        assert False, "expected TypeError"
    except TypeError:
        pass

    # Duplicate inheritable raises TypeError
    try:
        os.dup2(r, d1 + 13, True, inheritable=False)
        assert False, "expected TypeError"
    except TypeError:
        pass

    # Too many positional arguments raises TypeError
    try:
        os.dup2(r, d1 + 13, True, False)
        assert False, "expected TypeError"
    except TypeError:
        pass

    for fd in (d1, d2, d3, d4):
        os.close(fd)
finally:
    os.close(r)
    os.close(w)

print("posix_dup: ok")
