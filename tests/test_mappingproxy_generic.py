import collections
import dataclasses
import types

MP = types.MappingProxyType


# 1. Exact dir() surface vs object()
attrs = set(dir(MP({}))) - set(dir(object()))
assert attrs == {
    '__contains__',
    '__getitem__',
    '__class_getitem__',
    '__ior__',
    '__iter__',
    '__len__',
    '__or__',
    '__reversed__',
    '__ror__',
    'copy',
    'get',
    'items',
    'keys',
    'values',
}, sorted(attrs)


# 2. Constructor accepts dicts, subclasses, ChainMap, custom Mapping; rejects non-mappings/list/tuple
class CustomMapping(collections.abc.Mapping):
    def __init__(self, **kw):
        self._d = kw

    def __getitem__(self, k):
        return self._d[k]

    def __iter__(self):
        return iter(self._d)

    def __len__(self):
        return len(self._d)


cm = collections.ChainMap({'x': 1}, {'y': 2})
mp_cm = MP(cm)
assert mp_cm == cm
assert 'x' in mp_cm and 'y' in mp_cm and 'z' not in mp_cm
assert mp_cm['x'] == 1 and mp_cm['y'] == 2
assert len(mp_cm) == 2
assert sorted(mp_cm) == ['x', 'y']
assert mp_cm.get('x') == 1 and mp_cm.get('z') is None and mp_cm.get('z', 9) == 9
assert sorted(mp_cm.keys()) == ['x', 'y']
assert sorted(mp_cm.values()) == [1, 2]
assert sorted(mp_cm.items()) == [('x', 1), ('y', 2)]
cp = mp_cm.copy()
assert cp is not cm and isinstance(cp, collections.ChainMap) and cp == cm

for bad in (10, ("a", "tuple"), ["a", "list"]):
    try:
        MP(bad)
        raise AssertionError(f"should reject {bad!r}")
    except TypeError:
        pass


# 3. Custom dict subclass overrides respected
class CustomDict(dict):
    def __contains__(self, key):
        return True if key == 'magic' else dict.__contains__(self, key)

    def __iter__(self):
        return iter(('iter',))

    def __len__(self):
        return 500

    def __getitem__(self, key):
        return f"getitem={dict.__getitem__(self, key)}"

    def get(self, key, default=None):
        return f"get={dict.get(self, key, f'default={default!r}')}"

    def copy(self):
        return 'copy'

    def keys(self):
        return 'keys'

    def items(self):
        return 'items'

    def values(self):
        return 'values'


v = MP(CustomDict({'key': 'value'}))
assert 'key' in v and 'magic' in v and 'xxx' not in v
assert v['key'] == 'getitem=value'
assert tuple(v) == ('iter',)
assert len(v) == 500
assert v.copy() == 'copy'
assert v.get('key') == 'get=value'
assert v.get('xxx') == 'get=default=None'
assert v.get('xxx', 42) == 'get=default=42'
assert v.keys() == 'keys' and v.items() == 'items' and v.values() == 'values'


# 4. reversed()
d = {'a': 1, 'b': 2, 'foo': 0, 'c': 3, 'd': 4}
mp_r = MP(d)
del d['foo']
assert list(reversed(mp_r)) == ['d', 'c', 'b', 'a']


# 5. hash() delegates to underlying mapping
class HashableDict(dict):
    def __hash__(self):
        return 3844817361


try:
    hash(MP({'a': 1}))
    raise AssertionError("unhashable dict proxy should raise TypeError")
except TypeError:
    pass

hd = HashableDict({'a': 1})
assert hash(MP(hd)) == 3844817361


# 6. Union and |= error
mp_u = MP({'a': 1})
assert (mp_u | {'b': 2}) == {'a': 1, 'b': 2}
assert ({'b': 2} | mp_u) == {'b': 2, 'a': 1}
assert mp_u.__or__({'b': 2}) == {'a': 1, 'b': 2}
assert mp_u.__ror__({'b': 2}) == {'b': 2, 'a': 1}
for fn in (lambda: mp_u | 123, lambda: 123 | mp_u, lambda: mp_u.__or__(123)):
    try:
        fn()
        raise AssertionError("expected TypeError")
    except TypeError:
        pass
try:
    mp_u |= {'b': 2}
except TypeError as e:
    print("ior:", e)


# 7. Dataclass field with custom Mapping metadata
@dataclasses.dataclass
class DC:
    x: int = dataclasses.field(metadata=CustomMapping(a=10))


assert DC.__dataclass_fields__['x'].metadata['a'] == 10
assert 'a' in DC.__dataclass_fields__['x'].metadata
assert 'b' not in DC.__dataclass_fields__['x'].metadata

print("ok")
