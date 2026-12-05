# Differential test for types.ClassMethodDescriptorType, metaclass @classmethod
# binding, func.__dict__ descriptor preservation, and type.__call__ custom
# __new__ descriptors (all five inspect.TestSignatureObject scenarios).
import functools
import inspect
import types


def check(label, val):
    print(label, val)


# 1. types.ClassMethodDescriptorType is distinct from builtins.classmethod
d_fromkeys = dict.__dict__['fromkeys']
check('distinct_type', types.ClassMethodDescriptorType is not classmethod)
check('dict_fromkeys_type', type(d_fromkeys).__name__)
check('dict_fromkeys_is_cmd', type(d_fromkeys) is types.ClassMethodDescriptorType)
check('dict_fromkeys_not_cm', not isinstance(d_fromkeys, classmethod))
check('dict_fromkeys_repr', repr(d_fromkeys))
check('dict_fromkeys_name', d_fromkeys.__name__)
check('dict_fromkeys_qualname', d_fromkeys.__qualname__)
check('dict_fromkeys_objclass', d_fromkeys.__objclass__)
check('dict_fromkeys_has_func', hasattr(d_fromkeys, '__func__'))
check('dict_fromkeys_sig', d_fromkeys.__text_signature__)
check('dict_fromkeys_call', sorted(d_fromkeys(dict, ['a', 'b'], 7).items()))
check('dict_fromkeys_get_cls', sorted(d_fromkeys.__get__(None, dict)(['x'], 1).items()))
check('dict_fromkeys_get_inst', sorted(d_fromkeys.__get__({}, None)(['y'], 2).items()))

for bad_args in [(), (1,), (int, ['a'])]:
    try:
        d_fromkeys(*bad_args)
        check(f'bad_call_{len(bad_args)}', 'NO_EXC')
    except TypeError:
        check(f'bad_call_{len(bad_args)}', 'TypeError')

for bad_get in [(None, int), (1, int), (None, None)]:
    try:
        d_fromkeys.__get__(*bad_get)
        check(f'bad_get_{bad_get}', 'NO_EXC')
    except TypeError:
        check(f'bad_get_{bad_get}', 'TypeError')

try:
    types.ClassMethodDescriptorType()
    check('cmd_no_inst', 'NO_EXC')
except TypeError:
    check('cmd_no_inst', 'TypeError')

check('int_from_bytes_cmd', type(int.__dict__['from_bytes']) is types.ClassMethodDescriptorType)
check('obj_init_sub_cmd', type(object.__dict__['__init_subclass__']) is types.ClassMethodDescriptorType)
check('list_cgi_cmd', type(list.__dict__['__class_getitem__']) is types.ClassMethodDescriptorType)
check('py_cm_not_cmd', not isinstance(classmethod(lambda cls: cls), types.ClassMethodDescriptorType))


# 2. Metaclass @classmethod binding and inspect.signature on class with metaclass __call__
class MetaCM(type):
    @classmethod
    def __call__(cls, a):
        return (cls, a)

    @classmethod
    def meta_cm(cls, x):
        return (cls, x)


class SubCM(metaclass=MetaCM):
    def __init__(self, b):
        self.b = b


check('meta_cm_self', SubCM.meta_cm.__self__ is MetaCM)
check('meta_cm_getattr_self', getattr(SubCM, 'meta_cm').__self__ is MetaCM)
check('meta_cm_call', SubCM.meta_cm(9)[0] is MetaCM and SubCM.meta_cm(9)[1] == 9)
check('meta_call_self', SubCM.__call__.__self__ is MetaCM)
check('meta_call_invoke', SubCM(42)[0] is MetaCM and SubCM(42)[1] == 42)
check('sig_meta_call', str(inspect.signature(SubCM)))


# 3. Class with @classmethod __init__
class InitCM:
    @classmethod
    def __init__(cls, b, c=3):
        pass


check('sig_init_cm', str(inspect.signature(InitCM)))


# 4. Class with partialmethod __new__
def _make_obj(cls, x, y=2):
    obj = object.__new__(cls)
    obj.xy = (x, y)
    return obj


class NewPM:
    __new__ = functools.partialmethod(_make_obj, 10)


inst = NewPM()
check('new_pm_call', inst.xy)
check('new_pm_call2', NewPM(20).xy)
check('sig_new_pm', str(inspect.signature(NewPM)))


# 5. func.__dict__ descriptors (functools.partialmethod) & signature_without_self
class Spam:
    def ham():
        pass

    pm_bad = functools.partialmethod(ham)


check('pm_attr_is_pm', isinstance(Spam.pm_bad._partialmethod, functools.partialmethod))
check('pm_getattr_is_pm', isinstance(getattr(Spam.pm_bad, '_partialmethod'), functools.partialmethod))
try:
    inspect.signature(Spam.pm_bad)
    check('sig_pm_bad', 'NO_EXC')
except ValueError:
    check('sig_pm_bad', 'ValueError')


def plain_no_self():
    pass


class NoSelfCls:
    f = plain_no_self
    pm = functools.partialmethod(plain_no_self)


check('sig_noself_func', str(inspect.signature(NoSelfCls.f)))
try:
    inspect.signature(NoSelfCls().f)
    check('sig_noself_bound', 'NO_EXC')
except ValueError:
    check('sig_noself_bound', 'ValueError')


class WithVarargs:
    def g(*args, **kwargs):
        return args, kwargs

    pm = functools.partialmethod(g, 1)


check('sig_varargs_pm_cls', str(inspect.signature(WithVarargs.pm)))
check('sig_varargs_pm_inst', str(inspect.signature(WithVarargs().pm)))
