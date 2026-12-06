import types
import warnings
import _warnings

# 1. warn_explicit argument validation
for args, kwargs in [
    ((None, UserWarning, None, None), {}),
    ((None, None, None, 1), {}),
    ((None, Warning, None, 1), {"registry": 42}),
    (("msg", UserWarning, "f", 1), {"module_globals": True}),
]:
    try:
        _warnings.warn_explicit(*args, **kwargs)
        assert False, f"expected TypeError for {args} {kwargs}"
    except TypeError:
        pass

# 2. gh-86298 module_globals __loader__ / __spec__.loader checks
with warnings.catch_warnings(record=True) as w:
    warnings.simplefilter("always")
    for mg, exc_t in [
        ({"__name__": "bar", "__spec__": None}, ValueError),
        ({"__name__": "bar", "__loader__": None, "__spec__": None}, ValueError),
        ({"__name__": "bar", "__loader__": None, "__spec__": types.SimpleNamespace(loader=None)}, ValueError),
        ({"__name__": "bar", "__spec__": types.SimpleNamespace()}, AttributeError),
    ]:
        try:
            _warnings.warn_explicit("eggs", UserWarning, "bar", 1, module_globals=mg)
            assert False, f"expected {exc_t} for {mg}"
        except exc_t:
            pass
    assert len(w) == 0

with warnings.catch_warnings(record=True) as w:
    warnings.simplefilter("always")
    _warnings.warn_explicit(
        "eggs", UserWarning, "bar", 1,
        module_globals={"__name__": "bar", "__loader__": object(),
                        "__spec__": types.SimpleNamespace(loader=object())},
    )
    assert len(w) == 2
    assert w[0].category is DeprecationWarning
    assert w[1].category is UserWarning

# 3. Deleting warnings.filters falls back to last seen filter list
with warnings.catch_warnings():
    warnings.filterwarnings("error", "", UserWarning, "", 0)
    try:
        _warnings.warn("boom1", UserWarning)
        assert False
    except UserWarning:
        pass
    del warnings.filters
    try:
        _warnings.warn("boom2", UserWarning)
        assert False
    except UserWarning:
        pass

print("warnings_edges ok")
