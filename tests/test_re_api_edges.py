# Regression tests for re.Pattern / re.Match API edge cases:
# - keyword arguments on Pattern methods (string, pos, endpos, maxsplit, repl, count)
# - Pattern.groupindex is a read-only mappingproxy
# - copy.copy / copy.deepcopy on re.Match
# - weakref.ref / weakref.proxy on re.Pattern
# - Match.group(__index__)
# - re.sub / re.subn with bytearray replacement and subject
# - template octal escape overflow (> 0o377) and non-identifier Unicode \g<name>
import copy
import re
import weakref

# 1. Keyword arguments on Pattern methods
pat = re.compile(r'(ab)')
assert pat.match(string='abracadabra', pos=7, endpos=10).span() == (7, 9)
assert pat.fullmatch(string='abracadabra', pos=7, endpos=9).span() == (7, 9)
assert pat.search(string='abracadabra', pos=3, endpos=10).span() == (7, 9)
assert pat.findall(string='abracadabra', pos=3, endpos=10) == ['ab']
assert [m.span() for m in pat.finditer(string='abracadabra', pos=3, endpos=10)] == [(7, 9)]
assert pat.split(string='abracadabra', maxsplit=1) == ['', 'ab', 'racadabra']
assert pat.sub(repl='X', string='abracadabra', count=1) == 'Xracadabra'
assert pat.subn(repl='X', string='abracadabra', count=1) == ('Xracadabra', 1)
assert pat.scanner(string='abracadabra', pos=3, endpos=10).search().span() == (7, 9)

# 2. Pattern.groupindex is read-only
p_named = re.compile(r'(?P<first>a)(?P<other>b)')
assert p_named.groupindex['other'] == 2
try:
    p_named.groupindex['other'] = 0
    assert False, "expected TypeError"
except TypeError:
    pass

# 3. copy.copy / copy.deepcopy on Match
m = p_named.match('ab')
assert copy.copy(m) is m
assert copy.deepcopy(m) is m

# 4. weakref on Pattern
p_wr = re.compile(r'xyz')
assert weakref.ref(p_wr)() is p_wr
assert weakref.proxy(p_wr).pattern == 'xyz'

# 5. Match.group(__index__)
class Idx:
    def __init__(self, v):
        self.v = v
    def __index__(self):
        return self.v

assert m.group(Idx(1)) == 'a'
assert m[Idx(2)] == 'b'

# 6. bytearray replacement and subject in re.sub / re.subn
res = re.sub(b'y', bytearray(b'a'), bytearray(b'xyz'))
assert res == b'xaz' and type(res) is bytes
res2, cnt = re.subn(b'y', bytearray(b'a'), bytearray(b'xyz'))
assert res2 == b'xaz' and type(res2) is bytes and cnt == 1

# 7. Template octal escape overflow > 0o377
try:
    re.sub('x', r'\400', 'x')
    assert False, "expected re.error"
except re.error:
    pass

# 8. Template \g<©> non-identifier raises re.error (not IndexError)
try:
    re.sub('(a)', r'\g<\u00a9>', 'a')
    assert False, "expected re.error"
except re.error:
    pass

print("re_api_edges: ok")
