# The operators, constructors and reductions of the builtin types, asked for by
# name.
import contextvars
import copy
import pickle
import sys
import types

w = lambda: 0


class S:
    def __getitem__(self, i):
        return 1

    def __len__(self):
        return 4


class Unsized:
    def __getitem__(self, i):
        return 1


class N(types.SimpleNamespace):
    def __init__(self, x, **k):
        super().__init__(a=x, **k)


class N2(types.SimpleNamespace):
    pass


class Mod(types.ModuleType):
    def __getattribute__(self, n):
        if n == "zz":
            return 9
        return super().__getattribute__(n)


class G(ExceptionGroup):
    def __new__(cls, *a):
        return super().__new__(cls, *a)


class D:
    def f(self):
        return self.__class__.__name__


class D2(D):
    pass


m = types.ModuleType("mm")
m.__getattr__ = lambda n: "hook " + n

CASES = [
    '(1).__eq__()',
    '{}.keys().__and__()',
    'type(len).__repr__()',
    'type(len).__repr__(3)',
    'type(len).__eq__(len)',
    'type(len).__eq__(len,len,len)',
    'type(len).__hash__(len,1)',
    'range.__new__()',
    'range.__new__(3)',
    'range.__new__(list)',
    'ValueError.__new__()',
    'ValueError.__new__(3)',
    'ValueError.__new__(TypeError)',
    'ValueError.__new__(OSError)',
    'Exception.__new__(OSError)',
    "BaseException.__new__(ExceptionGroup,'a',[ValueError()])",
    'Exception.__new__(ValueError,1)',
    'type(sys.float_info).__new__(int)',
    'types.CellType.__new__(types.CellType,3).cell_contents',
    '{1:2}.keys().__rsub__({1,2})',
    '{1:2}.keys().__rsub__(3)',
    '{1:2}.keys().__sub__(3)',
    '{1:2}.keys().__sub__({2})',
    'types.CodeType._varname_from_oparg',
    '(lambda a,b:0).__code__._varname_from_oparg(1)',
    '(lambda a,b:0).__code__._varname_from_oparg(7)',
    "AttributeError('a',name='n',obj=3).__reduce__()",
    "AttributeError('a',name='n',obj=3).__getstate__()",
    "AttributeError('a').__getstate__()",
    "AttributeError('a',name=None).__getstate__()",
    "ImportError('a',name='n',path='p').__reduce__()",
    "ImportError('a').__reduce__()",
    "bytearray(b'a').__reduce_ex__(1)",
    "bytearray(b'a').__reduce_ex__(3)",
    "bytearray(b'').__reduce_ex__(3)",
    "bytearray(b'a').__reduce_ex__()",
    "bytearray(b'a').__reduce_ex__('x')",
    "types.SimpleNamespace.__dict__['__dict__']",
    'types.SimpleNamespace(a=1).__dict__',
    'types.SimpleNamespace(a=1).__init__(b=2)',
    'types.SimpleNamespace(a=1).__init__(3)',
    'types.SimpleNamespace(3)',
    'types.SimpleNamespace.__new__(types.SimpleNamespace,3,a=1)',
    'N(3,b=4)',
    'N2(b=4)',
    'N2(1)',
    'N2(a=1)==types.SimpleNamespace(a=1)',
    'copy.copy(N(3))',
    'None.__bool__()',
    'None.__repr__()',
    'None.__eq__(None)',
    'None.__eq__(3)',
    'None.__ne__(None)',
    'None.__ne__(3)',
    'len.__ne__(len)',
    'type(None).__ne__(None,None)',
    'None.__lt__(None)',
    'None.__hash__()==hash(None)',
    'NotImplemented.__repr__()',
    'iter(S()).__length_hint__()',
    'iter(Unsized()).__length_hint__()',
    'list(zip(range(2), iter(Unsized())))',
    'pickle.loads(pickle.dumps(ImportError("a", name="n"))).name',
    'ImportError("a").__dict__',
    'ImportError("a").path',
    "Mod('a').zz",
    "Mod('a').__name__",
    "Mod('a').qq",
    'm.foo',
    "m.__getattribute__('__name__')",
    "m.__getattribute__('nope')",
    "types.ModuleType.__repr__(Mod('a'))",
    "G('a',[ValueError(1)]).exceptions",
    "G('a')",
    "D().f.__getattribute__('__name__')",
    "D().f.__getattribute__('__func__').__name__",
    'D.f.__eq__(D.f)',
    '(lambda f:f.__eq__(f))(D().f)',
    'types.MethodType.__hash__(D().f)!=0',
    'D().f.__get__(D2())()',
    'dir(D().f)',
    'int.__or__(1,2)',
    '(int|str).__eq__(str|int)',
    '(int|str).__hash__()==hash(str|int)',
    'isinstance(1,int|str)',
    'issubclass(bool,int|str)',
    'list[int].__eq__(list[int])',
    "list[int].__getattribute__('append')",
    "list[int].__getattribute__('__origin__')",
    'property(len).getter(abs).fget',
    'property.getter',
    'property(len).setter(1,2)',
    'property(len).setter(abs).fset',
    'w.__code__.co_lines',
    'list(w.__code__.co_lines())',
    'len(list(w.__code__.co_positions()))',
    'w.__code__._co_code_adaptive==w.__code__.co_code',
    'types.CodeType.replace',
    "w.__code__.replace(co_name='q').co_name",
    'w.__code__.co_localsplusnames',
    'SystemExit(3).code',
    'SystemExit.code',
    "ImportError('q').msg",
    'ImportError.msg',
    "pickle.loads(pickle.dumps(AttributeError('a',name='n'))).args",
    'types.MappingProxyType({1:2}).__str__()',
    'types.MappingProxyType({1:2}).__eq__({1:2})',
    'types.MappingProxyType({}).__hash__()',
    'types.FunctionType.__new__(types.FunctionType,w.__code__,{})()',
    'types.FunctionType.__repr__(w)[:16]',
    "memoryview.__new__(memoryview,b'ab').tolist()",
    'reversed.__new__(reversed,[1,2]).__next__()',
    "contextvars.ContextVar.__new__(contextvars.ContextVar,'x').name",
    'contextvars.Token.__new__(contextvars.Token)',
    'contextvars.Context.__new__(contextvars.Context)',
    "pickle.PickleBuffer.__new__(pickle.PickleBuffer,b'a').raw().tolist()",
    'type(sys.flags).__repr__(sys.version_info)',
    'type(sys.version_info).__repr__(sys.version_info)[:16]',
    'type(sys.int_info).__new__(type(sys.int_info),(1,2,3,4))',
    'types.TracebackType.__new__(types.TracebackType,None,1,1,1)',
    'sys._getframe().__repr__()[:9]',
    '(x for x in ()).__repr__()[:18]',
    'types.CellType.__lt__(types.CellType(1),types.CellType(2))',
    'types.CellType(1).__eq__(types.CellType(1))',
    'isinstance(sys._getframe().__sizeof__(),int)',
    'type.__repr__(int)',
    'repr(type(type(sys.float_info).__new__))',
]
for case in CASES:
    try:
        answer = repr(eval(case))
        # An object's address, and what a later 3.12 prints around it.
        print(case, "->", answer.split(" at 0x")[0])
    except Exception as e:
        print(case, "!!", type(e).__name__, e)
