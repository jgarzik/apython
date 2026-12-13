# _posixsubprocess.fork_exec argument type checks and fds_to_keep validation,
# matching CPython's test_fork_exec and test_fork_exec_sorted_fd_sanity_check.

import _posixsubprocess
import gc

gc_was_enabled = gc.isenabled()
try:
    gc.enable()
    fn = lambda: None
    for args, exe_list, cwd, env_list in (
        (123, [b"exe"], None, [b"env"]),
        ([b"arg"], 123, None, [b"env"]),
        ([b"arg"], [b"exe"], 123, [b"env"]),
        ([b"arg"], [b"exe"], None, 123),
    ):
        try:
            _posixsubprocess.fork_exec(
                args, exe_list,
                True, (), cwd, env_list,
                -1, -1, -1, -1,
                1, 2, 3, 4,
                True, True, 0,
                False, [], 0, -1,
                fn, False,
            )
        except TypeError as exc:
            assert "takes exactly" not in str(exc), str(exc)
        else:
            raise AssertionError("expected TypeError")
        assert gc.isenabled()

    class BadInt:
        first = True

        def __init__(self, value):
            self.value = value

        def __int__(self):
            if self.first:
                self.first = False
                return self.value
            raise ValueError

    for fds_to_keep in (
        (-1, 2, 3, 4, 5),
        ("str", 4),
        (18, 23, 42, 2**63),
        (5, 4),
        (6, 7, 7, 8),
        (BadInt(1), BadInt(2)),
    ):
        try:
            _posixsubprocess.fork_exec(
                [b"false"], [b"false"],
                True, fds_to_keep, None, [b"env"],
                -1, -1, -1, -1,
                1, 2, 3, 4,
                True, True, 0,
                None, None, None, -1,
                None, True,
            )
        except ValueError:
            pass
        else:
            raise AssertionError(f"expected ValueError for {fds_to_keep!r}")
finally:
    if not gc_was_enabled:
        gc.disable()

print("OK")
