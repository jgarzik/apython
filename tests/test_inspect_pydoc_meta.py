import inspect
import io
import pydoc
import tokenize


# 1. Metaclass __getattr__ fallback (VirtualAttribute in inspect & pydoc)
class Meta(type):
    def __dir__(cls):
        return ['__class__', '__module__', '__name__', 'BOOM']

    def __getattr__(cls, name):
        if name == 'BOOM':
            return 42
        return super().__getattr__(name)


class Class(metaclass=Meta):
    pass


assert Class.BOOM == 42
assert getattr(Class, 'BOOM') == 42
assert inspect.Attribute('BOOM', 'data', Meta, 42) in inspect.classify_class_attrs(Class)
doc = pydoc.render_doc(Class, renderer=pydoc.plaintext)
assert 'BOOM = 42' in doc, doc


# 2. Lazy tokenize.generate_tokens (inspect.getblock stops before outer dedent)
lines = [
    '        def g():\n',
    '            "doc"\n',
    '            return 42\n',
    '    return X\n',
]
block = inspect.getblock(lines)
assert block == lines[:3], block


# 3. func_call checks unexpected/multiple/posonly kwargs BEFORE too-many-positional
for fn, expected_substr in [
    (lambda: (lambda: None)(1, x=2), "unexpected keyword argument 'x'"),
    (lambda: (lambda a: None)(1, 2, a=3), "multiple values for argument 'a'"),
    (lambda: (lambda a, /: None)(1, 2, a=3), "positional-only arguments passed as keyword"),
    (lambda: (lambda *, a: None)(1, a=2), "1 positional argument (and 1 keyword-only argument) were given"),
    (lambda: (lambda *, a, b: None)(1, 2, a=1, b=2), "2 positional arguments (and 2 keyword-only arguments) were given"),
]:
    try:
        fn()
        raise AssertionError("expected TypeError")
    except TypeError as e:
        assert expected_substr in str(e), (expected_substr, str(e))


# 4. bool.__new__ and bitwise ops in bool.__dict__ (classify_class_attrs)
attrs = [(a.name, a.kind, a.defining_class) for a in inspect.classify_class_attrs(bool)]
assert ('__new__', 'static method', bool) in attrs
assert ('__and__', 'method', bool) in attrs
assert ('__or__', 'method', bool) in attrs
assert ('__xor__', 'method', bool) in attrs
assert bool.__new__(bool, 1) is True
assert bool.__new__(bool, 0) is False
assert bool.__and__(True, False) is False
assert bool.__and__(True, 1) == 1


# 5. getset_descriptor exposes __name__/__qualname__/__objclass__ in dir()
class Empty:
    pass


wr = Empty.__dict__['__weakref__']
for attr in ('__name__', '__qualname__', '__objclass__', '__doc__'):
    assert attr in dir(wr), (attr, dir(wr))


# 6. Heaptype Clinic-style __text_signature__ from __doc__ + io.BufferedReader
DEFAULT_BUFFER_SIZE = 8192


class ClinicDocClass:
    """ClinicDocClass(raw, buffer_size=DEFAULT_BUFFER_SIZE)\n--\n\nDoc body."""


assert ClinicDocClass.__text_signature__ == '(raw, buffer_size=DEFAULT_BUFFER_SIZE)'
assert str(inspect.signature(ClinicDocClass)) == '(raw, buffer_size=8192)'
assert io.BufferedReader.__text_signature__ == '(raw, buffer_size=DEFAULT_BUFFER_SIZE)'


class MyBR(io.BufferedReader):
    pass


assert str(inspect.signature(MyBR)) == '(raw, buffer_size=8192)'

print("ok")
