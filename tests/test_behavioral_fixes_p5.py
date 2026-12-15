"""Regression tests for Phase 5 behavioral conformance fixes."""

import _sre
import ast
import builtins
import dis
import socket
import sys
import tempfile
import types


def _check_raises(exc_type, fn, *args, **kwargs):
    try:
        fn(*args, **kwargs)
    except exc_type:
        return True
    except BaseException as e:
        raise AssertionError(
            f"expected {exc_type.__name__}, got {type(e).__name__}: {e}"
        )
    raise AssertionError(f"expected {exc_type.__name__}, did not raise")


def test_socket_listen_backlog_overflow():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as srv:
        srv.bind(("127.0.0.1", 0))
        _check_raises(OverflowError, srv.listen, 2**31)
        _check_raises(OverflowError, srv.listen, -(2**31) - 1)
    s1, s2 = socket.socketpair()
    try:
        _check_raises(OverflowError, s1.shutdown, 2**31)
        _check_raises(OverflowError, s1.shutdown, -(2**31) - 1)
    finally:
        s1.close()
        s2.close()


def test_sre_compile_code_overflow():
    _check_raises(OverflowError, _sre.compile, "abc", 0, [2**128], 0, {}, ())
    _check_raises(OverflowError, _sre.compile, "abc", 0, [2**32], 0, {}, ())
    _check_raises(OverflowError, _sre.compile, "abc", 0, [-1], 0, {}, ())
    _check_raises(TypeError, _sre.compile, "", 0, ["abc"], 0, {}, ())


def _external_getitem(self, i):
    return f"Foreign getitem: {super().__getitem__(i)}"


def test_super_outside_class_and_closure_injection():
    # Outside a class body, super().attr must raise RuntimeError, not NameError
    _check_raises(RuntimeError, _external_getitem, [1, 2, 3], 0)

    # Injecting __class__ closure cell via CodeType.replace makes zero-arg super() work
    COPY_FREE_VARS = dis.opmap["COPY_FREE_VARS"]

    def create_closure(__class__):
        return (lambda: __class__).__closure__

    c = _external_getitem.__code__
    c2 = c.replace(
        co_freevars=c.co_freevars + ("__class__",),
        co_code=bytes([COPY_FREE_VARS, 1]) + c.co_code,
    )

    class List(list):
        pass

    List.__getitem__ = types.FunctionType(
        c2, globals(), "__getitem__", _external_getitem.__defaults__, create_closure(List)
    )
    assert List.__getitem__.__closure__[0].cell_contents is List
    assert List([10, 20, 30])[1] == "Foreign getitem: 20"


def test_import_bug_traceback_no_wrapper_frame():
    importlib_ext = sys.modules["_frozen_importlib_external"]
    old_exec = importlib_ext.SourceLoader.exec_module
    with tempfile.TemporaryDirectory() as tmpdir:
        mod_name = "_apython_tb_probe_mod_xyz"
        with open(tmpdir + "/" + mod_name + ".py", "w") as f:
            f.write("")
        sys.path.insert(0, tmpdir)
        try:
            def broken_exec_module(*args):
                1 / 0

            importlib_ext.SourceLoader.exec_module = broken_exec_module
            try:
                __import__(mod_name)
                raise AssertionError("expected ZeroDivisionError")
            except ZeroDivisionError as exc:
                files = []
                tb = exc.__traceback__
                while tb is not None:
                    fn = tb.tb_frame.f_code.co_filename
                    if not files or fn != files[-1]:
                        files.append(fn)
                    tb = tb.tb_next
                assert len(files) == 3, files
                assert files[0].endswith("test_behavioral_fixes_p5.py"), files
                assert "<frozen importlib" in files[1], files
                assert files[2].endswith("test_behavioral_fixes_p5.py"), files
        finally:
            importlib_ext.SourceLoader.exec_module = old_exec
            sys.path.remove(tmpdir)
            sys.modules.pop(mod_name, None)


def test_ast_reload_and_sys_modules():
    orig = sys.modules.get("_ast")
    try:
        sys.modules.pop("_ast", None)
        import _ast as ast1
        sys.modules.pop("_ast", None)
        import _ast as ast2
        assert ast1 is not ast2
        assert ast1.AST is ast2.AST

        tree = compile("x + 1", "<string>", "eval", flags=ast.PyCF_ONLY_AST)
        code = compile(tree, "<string>", "eval")
        assert isinstance(code, types.CodeType)

        # compile() on an AST must not trigger builtins.__import__('_ast')
        sys.modules.pop("_ast", None)
        lazy_mod = object()
        orig_import = builtins.__import__

        def my_import(name, *args, **kw):
            sys.modules[name] = lazy_mod
            return lazy_mod

        builtins.__import__ = my_import
        try:
            tree2 = compile("x + 2", "<string>", "eval", flags=ast.PyCF_ONLY_AST)
            code2 = compile(tree2, "<string>", "eval")
            assert isinstance(code2, types.CodeType)
            assert "_ast" not in sys.modules
        finally:
            builtins.__import__ = orig_import
    finally:
        if orig is not None:
            sys.modules["_ast"] = orig


test_socket_listen_backlog_overflow()
test_sre_compile_code_overflow()
test_super_outside_class_and_closure_injection()
test_import_bug_traceback_no_wrapper_frame()
test_ast_reload_and_sys_modules()
print("OK")
