import functools
import inspect


# 1. functools.update_wrapper on a builtin type must not let __dict__ shadow __name__
def wrapper(*args):
    pass


functools.update_wrapper(wrapper, int)
assert wrapper.__name__ == 'int', repr(wrapper.__name__)
assert wrapper.__qualname__ == 'int', repr(wrapper.__qualname__)
assert wrapper.__annotations__ == {}
assert wrapper.__type_params__ == ()


# 2. Function __name__ and __qualname__ are data descriptors, not shadowed by __dict__
def sample():
    pass


sample.__dict__['__name__'] = 'WRONG'
sample.__dict__['__qualname__'] = 'WRONG'
assert sample.__name__ == 'sample'
assert sample.__qualname__ == 'sample'


# 3. functools.wraps preserves identity of __type_params__ (() is ())
def target():
    pass


@functools.wraps(target)
def wrapped():
    pass


assert wrapped.__type_params__ is target.__type_params__


# 4. _functools.cmp_to_key and _lru_cache_wrapper signatures
import _functools

assert str(inspect.signature(_functools.cmp_to_key)) == '(mycmp)'


@functools.lru_cache(1)
def cached():
    return 1


assert str(inspect.signature(cached.cache_info)) == '()'
assert str(inspect.signature(cached.cache_clear)) == '()'


# 5. wrapper_descriptor.__get__ signature (test_types.test_dunder_get_signature)
sig = inspect.signature(object.__init__.__get__)
assert list(sig.parameters) == ['instance', 'owner']
assert sig.parameters['owner'].default is None

print("ok")
