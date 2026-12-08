"""Private protocol 0-5 serialization bridge for the native _pickle module.

Imported lazily by src/modules/pickle.asm on first Pickler/Unpickler/dump/load
operation, avoiding any circular import during stdlib/pickle.py startup.
"""

import copyreg
import io
import pickle
import struct
import _pickle

_PICKLE_FILE = getattr(pickle, "__file__", None)
_STRUCT_FILE = getattr(struct, "__file__", None)
try:
    import _struct as _struct_mod
    _CSTRUCT_FILE = getattr(_struct_mod, "__file__", None)
except Exception:
    _CSTRUCT_FILE = None

_INTERNAL_FILES = frozenset(
    f for f in (_PICKLE_FILE, _STRUCT_FILE, _CSTRUCT_FILE, __file__) if f
)

_UNSET = object()


def _innermost_file(exc):
    tb = exc.__traceback__
    while tb is not None and tb.tb_next is not None:
        tb = tb.tb_next
    if tb is None:
        return None
    return tb.tb_frame.f_code.co_filename


def _has_override(owner, base_cls, attr):
    d = getattr(owner, "__dict__", None)
    if d is not None and attr in d:
        return True
    for cls in type(owner).__mro__:
        if cls is base_cls:
            return False
        if attr in cls.__dict__:
            return True
    return False


class _StrictUnframer(pickle._Unframer):
    def load_frame(self, frame_size):
        if self.current_frame and self.current_frame.read() != b"":
            raise _pickle.UnpicklingError(
                "beginning of a new frame before end of current frame"
            )
        data = self.file_read(frame_size)
        if len(data) < frame_size:
            raise _pickle.UnpicklingError("pickle data was truncated")
        self.current_frame = io.BytesIO(data)

    def readinto(self, buf):
        if self.current_frame:
            n = self.current_frame.readinto(buf)
            if n == 0 and len(buf) != 0:
                self.current_frame = None
                data = self.file_read(len(buf))
                if len(data) < len(buf):
                    raise _pickle.UnpicklingError("pickle data was truncated")
                buf[:] = data
                return len(buf)
            if n < len(buf):
                raise _pickle.UnpicklingError(
                    "pickle exhausted before end of frame"
                )
            return n
        data = self.file_read(len(buf))
        if len(data) < len(buf):
            raise _pickle.UnpicklingError("pickle data was truncated")
        buf[:] = data
        return len(buf)


class _PicklerBridge(pickle._Pickler):
    def __init__(self, file, protocol=None, fix_imports=True,
                 buffer_callback=None):
        super().__init__(file, protocol=protocol, fix_imports=fix_imports,
                         buffer_callback=buffer_callback)
        self._owners = []
        self._custom_pid = _UNSET
        self._has_dispatch_table = False

    def persistent_id(self, obj):
        if self._owners:
            owner = self._owners[-1]
            if _has_override(owner, _pickle.Pickler, "persistent_id"):
                return getattr(owner, "persistent_id")(obj)
        if self._custom_pid is not _UNSET:
            return self._custom_pid(obj)
        return None

    def reducer_override(self, obj):
        if self._owners:
            owner = self._owners[-1]
            fn = getattr(owner, "reducer_override", None)
            if fn is not None:
                return fn(obj)
        return NotImplemented

    def save(self, obj, save_persistent_id=True):
        t = type(obj)
        if t not in self.dispatch:
            # C _pickle calls __reduce_ex__ whenever it exists on the type
            # (even if set to None), rather than silently falling back to __reduce__.
            for cls in t.__mro__:
                if "__reduce_ex__" in cls.__dict__:
                    if cls.__dict__["__reduce_ex__"] is None:
                        raise TypeError("'NoneType' object is not callable")
                    break
        return super().save(obj, save_persistent_id=save_persistent_id)

    def save_reduce(self, func, args, state=None, listitems=None,
                    dictitems=None, state_setter=None, *, obj=None):
        if func is copyreg.__newobj_ex__:
            if not isinstance(args, tuple):
                raise _pickle.PicklingError(
                    "args from save_reduce() must be a tuple"
                )
            if len(args) != 3:
                raise _pickle.PicklingError(
                    "__newobj_ex__ args must be a 3-tuple"
                )
            if not isinstance(args[1], tuple):
                raise _pickle.PicklingError(
                    "second element of __newobj_ex__ args must be a tuple"
                )
            if not isinstance(args[2], dict):
                raise _pickle.PicklingError(
                    "third element of __newobj_ex__ args must be a dict"
                )
        if listitems is not None and not hasattr(listitems, "__next__"):
            raise _pickle.PicklingError(
                "fourth element of the tuple returned by __reduce__ "
                "must be an iterator, not %s" % type(listitems).__name__
            )
        if dictitems is not None and not hasattr(dictitems, "__next__"):
            raise _pickle.PicklingError(
                "fifth element of the tuple returned by __reduce__ "
                "must be an iterator, not %s" % type(dictitems).__name__
            )
        if state_setter is not None and not callable(state_setter):
            raise _pickle.PicklingError(
                "sixth element of the tuple returned by __reduce__ "
                "must be a callable, not %s" % type(state_setter).__name__
            )
        return super().save_reduce(
            func, args, state=state, listitems=listitems,
            dictitems=dictitems, state_setter=state_setter, obj=obj,
        )


class _UnpicklerBridge(pickle._Unpickler):
    dispatch = pickle._Unpickler.dispatch.copy()

    def __init__(self, file, *, fix_imports=True, encoding="ASCII",
                 errors="strict", buffers=None):
        super().__init__(file, fix_imports=fix_imports, encoding=encoding,
                         errors=errors, buffers=buffers)
        self._owners = []
        self._custom_pload = _UNSET

    def find_class(self, module, name):
        if self._owners:
            owner = self._owners[-1]
            if _has_override(owner, _pickle.Unpickler, "find_class"):
                return getattr(owner, "find_class")(module, name)
        return super().find_class(module, name)

    def persistent_load(self, pid):
        if self._owners:
            owner = self._owners[-1]
            if _has_override(owner, _pickle.Unpickler, "persistent_load"):
                return getattr(owner, "persistent_load")(pid)
        if self._custom_pload is not _UNSET:
            return self._custom_pload(pid)
        raise _pickle.UnpicklingError("unsupported persistent id encountered")

    def load_global(self):
        mod_line = self.readline()
        name_line = self.readline()
        module = mod_line[:-1].decode("utf-8")
        name = name_line[:-1].decode("utf-8")
        if not module or not name:
            raise _pickle.UnpicklingError("pickle data was truncated")
        klass = self.find_class(module, name)
        self.append(klass)

    dispatch[pickle.GLOBAL[0]] = load_global

    def load(self):
        if not hasattr(self, "_file_read"):
            raise _pickle.UnpicklingError(
                "Unpickler.__init__() was not called by Unpickler.__init__()"
            )
        unframer = _StrictUnframer(self._file_read, self._file_readline)
        self._unframer = unframer
        raw_read = unframer.read
        raw_readline = unframer.readline

        def _strict_read(n):
            data = raw_read(n)
            if len(data) < n:
                raise _pickle.UnpicklingError("pickle data was truncated")
            return data

        def _strict_readline():
            line = raw_readline()
            if not line.endswith(b"\n"):
                raise _pickle.UnpicklingError("pickle data was truncated")
            return line

        self.read = _strict_read
        self.readinto = unframer.readinto
        self.readline = _strict_readline
        self.metastack = []
        self.stack = []
        self.append = self.stack.append
        self.proto = 0
        dispatch = self.dispatch
        try:
            while True:
                key = raw_read(1)
                if not key:
                    raise EOFError("Ran out of input")
                if not isinstance(key, (bytes, bytearray)):
                    raise TypeError(
                        "read() must return bytes, not %s" % type(key).__name__
                    )
                code = key[0]
                handler = dispatch.get(code)
                if handler is None:
                    raise _pickle.UnpicklingError(
                        "invalid load key, '\\x%02x'." % code
                    )
                try:
                    handler(self)
                except pickle._Stop as stopinst:
                    if self.metastack:
                        raise _pickle.UnpicklingError(
                            "unexpected MARK found"
                        ) from None
                    return stopinst.value
                except IndexError as e:
                    if _innermost_file(e) in _INTERNAL_FILES:
                        raise _pickle.UnpicklingError(
                            "unpickling stack underflow"
                        ) from None
                    raise
                except struct.error as e:
                    if _innermost_file(e) in _INTERNAL_FILES:
                        raise _pickle.UnpicklingError(
                            "pickle data was truncated"
                        ) from None
                    raise
                except EOFError as e:
                    if _innermost_file(e) in _INTERNAL_FILES:
                        raise _pickle.UnpicklingError(
                            "pickle data was truncated"
                        ) from None
                    raise
        except pickle._Stop as stopinst:
            return stopinst.value


# ---------------------------------------------------------------------------
# Entry points called by src/modules/pickle.asm
# ---------------------------------------------------------------------------

def pickler_init(owner, file, protocol=None, fix_imports=True,
                 buffer_callback=None):
    return _PicklerBridge(
        file, protocol=protocol, fix_imports=fix_imports,
        buffer_callback=buffer_callback,
    )


def pickler_dump(owner, impl, obj):
    impl._owners.append(owner)
    try:
        # Honor subclass-defined dispatch_table if set on class
        if (not impl._has_dispatch_table
                and _has_override(owner, _pickle.Pickler,
                                  "dispatch_table")):
            impl.dispatch_table = getattr(owner, "dispatch_table")
            try:
                return impl.dump(obj)
            finally:
                if not impl._has_dispatch_table and hasattr(impl, "dispatch_table"):
                    del impl.dispatch_table
        return impl.dump(obj)
    finally:
        impl._owners.pop()


def pickler_clear_memo(impl):
    if impl is not None:
        impl.clear_memo()


def pickler_get_memo(impl):
    if impl is None:
        return {}
    return impl.memo


def pickler_set_memo(impl, val):
    if not isinstance(val, dict):
        raise TypeError(
            "'memo' attribute must be a PicklerMemoProxy object or dict, not %s"
            % type(val).__name__
        )
    new_memo = {}
    for _, entry in val.items():
        if not isinstance(entry, tuple) or len(entry) != 2:
            raise TypeError("'memo' values must be 2-item tuples")
        idx, obj = entry
        if not isinstance(idx, int):
            raise TypeError("memo key must be integers")
        if idx < 0:
            raise ValueError("memo key must be positive integers.")
        new_memo[id(obj)] = (idx, obj)
    if impl is not None:
        impl.memo = new_memo


def pickler_get_fast(impl):
    if impl is None:
        return 0
    return 1 if impl.fast else 0


def pickler_set_fast(impl, val):
    flag = 1 if val else 0
    if impl is not None:
        impl.fast = bool(flag)


def pickler_get_bin(impl):
    if impl is None:
        return 0
    return 1 if impl.bin else 0


def pickler_get_dispatch_table(impl):
    if impl is None or not impl._has_dispatch_table:
        raise AttributeError(
            "'_pickle.Pickler' object has no attribute 'dispatch_table'"
        )
    return impl.dispatch_table


def pickler_set_dispatch_table(impl, val):
    if impl is None:
        raise _pickle.PicklingError(
            "Pickler.__init__() was not called by _pickle.Pickler.__init__()"
        )
    impl.dispatch_table = val
    impl._has_dispatch_table = True


def pickler_del_dispatch_table(impl):
    if impl is None or not impl._has_dispatch_table:
        raise AttributeError("dispatch_table")
    del impl.dispatch_table
    impl._has_dispatch_table = False


def pickler_get_persistent_id(impl):
    if impl is None or impl._custom_pid is _UNSET:
        raise AttributeError("persistent_id")
    return impl._custom_pid


def pickler_set_persistent_id(impl, val):
    if not callable(val):
        raise TypeError("persistent_id must be a callable taking one argument")
    if impl is not None:
        impl._custom_pid = val


def unpickler_init(owner, file, *, fix_imports=True, encoding="ASCII",
                   errors="strict", buffers=()):
    return _UnpicklerBridge(
        file, fix_imports=fix_imports, encoding=encoding,
        errors=errors, buffers=buffers,
    )


def unpickler_load(owner, impl):
    impl._owners.append(owner)
    try:
        return impl.load()
    finally:
        impl._owners.pop()


def unpickler_find_class(impl, module, name):
    if impl is None:
        tmp = _UnpicklerBridge(io.BytesIO())
        return pickle._Unpickler.find_class(tmp, module, name)
    return pickle._Unpickler.find_class(impl, module, name)


def unpickler_get_memo(impl):
    if impl is None:
        return {}
    return impl.memo


def unpickler_set_memo(impl, val):
    if not isinstance(val, dict):
        raise TypeError(
            "'memo' attribute must be an UnpicklerMemoProxy object or dict, not %s"
            % type(val).__name__
        )
    new_memo = {}
    for k, v in val.items():
        if not isinstance(k, int):
            raise TypeError("memo key must be integers")
        if k < 0:
            raise ValueError("memo key must be positive integers.")
        new_memo[k] = v
    if impl is not None:
        impl.memo = new_memo


def unpickler_get_persistent_load(impl):
    if impl is None or impl._custom_pload is _UNSET:
        raise AttributeError("persistent_load")
    return impl._custom_pload


def unpickler_set_persistent_load(impl, val):
    if not callable(val):
        raise TypeError(
            "persistent_load must be a callable taking one argument"
        )
    if impl is not None:
        impl._custom_pload = val


def dump(obj, file, protocol=None, *, fix_imports=True, buffer_callback=None):
    _pickle.Pickler(
        file, protocol, fix_imports=fix_imports,
        buffer_callback=buffer_callback,
    ).dump(obj)


def dumps(obj, protocol=None, *, fix_imports=True, buffer_callback=None):
    f = io.BytesIO()
    _pickle.Pickler(
        f, protocol, fix_imports=fix_imports,
        buffer_callback=buffer_callback,
    ).dump(obj)
    return f.getvalue()


def load(file, *, fix_imports=True, encoding="ASCII", errors="strict",
         buffers=()):
    return _pickle.Unpickler(
        file, fix_imports=fix_imports, encoding=encoding,
        errors=errors, buffers=buffers,
    ).load()


def loads(data, /, *, fix_imports=True, encoding="ASCII", errors="strict",
          buffers=()):
    if isinstance(data, str):
        raise TypeError("a bytes-like object is required, not 'str'")
    return _pickle.Unpickler(
        io.BytesIO(data), fix_imports=fix_imports, encoding=encoding,
        errors=errors, buffers=buffers,
    ).load()
