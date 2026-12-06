# Regression tests for SRE engine and character-class/casefold conformance:
# - Mark save/restore on ASSERT_NOT, REPEAT_ONE, MIN_REPEAT_ONE backtracking
# - Unicode \d decimal digits and Unicode case-insensitive matching/ranges/sets
# - Anchor fast-exit in re.search('^...', huge_str)
# - memoryview replacement in re.sub, non-ASCII bytes \g<name>, huge int group
import re
import time

# 1. Mark save/restore bugs
assert re.match(r'(?!(a)b)(?:a)', 'a').groups() == (None,)
assert re.match(r'(?!(ab)c)ab', 'ab').groups() == (None,)
assert re.match(r'a*?(?:(a)|b)c', 'abc').groups() == (None,)
assert re.match(r'a*(?:(a)|b)c', 'abc').groups() == (None,)
assert re.match(r'^([ab]*?)(?=(b)?)c', 'abc').groups() == ('ab', None)
assert re.match(r'^([ab]*?)(?!(b))c', 'abc').groups() == ('ab', None)
assert re.match(r'^([ab]*?)(?<!(a))c', 'abc').groups() == ('ab', None)

# 2. Unicode case folding & ranges & sets
assert re.match(r'K', '\u212a', re.I) is not None
assert re.match(r'[\u0430-\u045f]', '\u0400', re.I) is not None
assert re.match(r'[19\u0400]', '\u0450', re.I) is not None
assert re.match(r'^\d$', '\uff10').group(0) == '\uff10'  # FULLWIDTH DIGIT ZERO
assert re.match(r'^\d$', '\U0001d7ce').group(0) == '\U0001d7ce'  # MATH BOLD DIGIT ZERO

# 3. Search anchor fast-exit
t0 = time.monotonic()
assert re.search(r'^b', 'a' * 200000) is None
assert time.monotonic() - t0 < 0.2

# 4. memoryview replacement in re.sub
assert re.sub(b'y', memoryview(b'a'), memoryview(b'xyz')) == b'xaz'

# 5. Non-ASCII group name in bytes template raises re.error
try:
    re.sub(b'(?P<a>x)', b'\\g<\xc2\xb5>', b'xx')
    assert False, "expected re.error"
except re.error:
    pass

# 6. Huge integer group index raises IndexError
m = re.match('(a)', 'a')
try:
    m.group(1 << 1000)
    assert False, "expected IndexError"
except IndexError:
    pass

print("re_engine_char: ok")
