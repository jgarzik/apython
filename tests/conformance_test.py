"""Host-side tests for conformance reporting and the CPython source probe."""

import contextlib
import doctest
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from conformance import (
    MEMORY_KIB_OVERRIDES, NAMED_MODULES, matches, module_memory_bytes,
    module_timeout_seconds, read_outcomes, read_scope, report, run_module,
    sweep,
)
import conformance_worker


DONE = ("done", "", "")


class ConformanceTests(unittest.TestCase):
    def test_only_unqualified_passes_count(self):
        status, passed, skips = read_outcomes([
            ("pass", "clean", ""),
            ("pass", "skipped_subtest", ""),
            ("skip", "skipped_subtest", "feature unavailable"),
            ("fail", "failing_subtest", ""),
            ("error", "failing_subtest", ""),
            ("xfail", "known_failure", ""),
            ("xpass", "unexpected_success", ""),
            DONE,
        ], 1)
        self.assertEqual(status, "COMPLETE")
        self.assertEqual(passed, {"clean"})
        self.assertEqual(skips, {"skipped_subtest": "feature unavailable"})

    def test_interrupted_runs_cannot_contribute_passes(self):
        for code, expected in [(None, "HANG"), (-11, "SIGNAL SIGSEGV"),
                               (0, "INCOMPLETE"), (1, "ERROR")]:
            with self.subTest(code=code):
                status, passed, _ = read_outcomes([("pass", "partial", "")], code)
                self.assertEqual(status, expected)
                self.assertEqual(passed, set())

    def test_loader_import_failure(self):
        status, passed, _ = read_outcomes([
            ("error", "unittest.loader._FailedTest.test_example", ""),
            DONE,
        ], 1)
        self.assertEqual(status, "IMPORT")
        self.assertEqual(passed, set())

    def test_score_uses_matching_ids(self):
        rows = [
            ("files", "test_file", ("COMPLETE", {"a", "extra"}, {"b": "missing"}),
             ("COMPLETE", {"a", "b"}, {})),
            ("packages", "test_pkg", ("COMPLETE", {"x"}, {}),
             ("COMPLETE", {"x"}, {"y": "host"})),
        ]
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            report(rows, ["b"])
        self.assertIn("files: 1/2 (50.00%)", output.getvalue())
        self.assertIn("combined: 2/3 (66.67%)", output.getvalue())
        self.assertIn("2/2 (100.00%) mission", output.getvalue())
        self.assertNotIn("1 missing", output.getvalue())
        self.assertNotIn("1 host", output.getvalue())

    def test_recording_handles_subtest_and_test_case_method_name(self):
        class CaseWithTestCaseMethod(unittest.TestCase):
            def test_case(self):
                pass

        buf = io.StringIO()
        conformance_worker.events = buf
        conformance_worker.module = "test.test_fnmatch"
        res = conformance_worker.RecordingResult(io.StringIO(), False, 0)
        tc = CaseWithTestCaseMethod("test_case")
        res.record("pass", tc)
        sub = unittest.case._SubTest(tc, "msg", {"k": 1})
        res.record("skip", sub, "reason")
        rows = [json.loads(line) for line in buf.getvalue().splitlines()]
        self.assertEqual(rows[0][0], "pass")
        self.assertTrue(rows[0][1].endswith("CaseWithTestCaseMethod.test_case"))
        self.assertEqual(rows[1][0], "skip")
        self.assertEqual(rows[1][1], rows[0][1])
        self.assertEqual(rows[1][2], "reason")

    def test_module_doctest_has_exact_scope_id(self):
        doc = doctest.DocTest([], {}, "__main__", "test_syntax.py", 0, "")
        buf = io.StringIO()
        with patch.object(conformance_worker, "events", buf, create=True), \
             patch.object(conformance_worker, "module", "test.test_syntax", create=True):
            res = conformance_worker.RecordingResult(io.StringIO(), False, 0)
            res.record("fail", doctest.DocTestCase(doc))
        outcome, name, _ = json.loads(buf.getvalue())
        self.assertEqual(outcome, "fail")
        self.assertEqual(name, "test.test_syntax")
        self.assertTrue(matches(name, ["test.test_syntax"]))
        self.assertFalse(matches("test.test_syntax.SyntaxTestCase.test_invalid", [name]))

    def test_retests_reach_suites_that_import_helpers(self):
        rule = "test.pickletester.AbstractPicklingErrorTests.test_bad_ext_code"
        args = SimpleNamespace(
            apython=Path(sys.executable), cpython=Path(sys.executable),
            lib=Path(sys.base_prefix), jobs=1, file_timeout=10, memory_kib=100_000,
        )
        with tempfile.TemporaryDirectory() as directory, \
             patch("conformance.run_module", return_value=("COMPLETE", set(), {})) as run, \
             contextlib.redirect_stdout(io.StringIO()):
            sweep(args, [("files", "test_pickle", None)], Path(directory),
                  {"exclude": [], "retest": [rule]})
        self.assertEqual([(call.args[0], list(call.args[-2])) for call in run.call_args_list],
                         [("ap", [rule]), ("cp", [])])

    def test_report_separates_crashes_timeouts_behavioral_skips_and_exclusions(self):
        rows = [
            ("files", "test_ok",
             ("COMPLETE", {"a"}, {"s": "missing"}),
             ("COMPLETE", {"a", "s", "f", "ex"}, {})),
            ("files", "test_crash",
             ("SIGNAL SIGSEGV", set(), {}),
             ("COMPLETE", {"c1", "c2"}, {})),
            ("files", "test_hang",
             ("HANG", set(), {}),
             ("COMPLETE", {"h1"}, {})),
            ("packages", "test_err",
             ("IMPORT", set(), {}),
             ("COMPLETE", {"e1"}, {})),
        ]
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            report(rows, ["ex"])
        text = output.getvalue()
        self.assertIn(
            "breakdown: crashes=2 (1 modules), timeouts=1 (1 modules), "
            "module_errors=1 (1 modules), behavioral=1 (1 modules), "
            "skips=1, excluded=1",
            text,
        )
        self.assertIn("2 test_crash (SIGNAL SIGSEGV)", text)
        self.assertIn("1 test_hang (HANG)", text)
        self.assertIn("1 test_err (IMPORT)", text)
        self.assertIn("1 test_ok", text)
        self.assertIn("1 missing", text)

    def test_run_module_disables_user_site(self):
        captured = {}

        class FakePopen:
            def __init__(self, command, **kwargs):
                captured["env"] = kwargs["env"]
                self.pid = 999999

            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

            def wait(self, timeout=None):
                return 0

        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory)
            with patch("conformance.subprocess.Popen", FakePopen), \
                 patch("conformance.os.killpg"):
                run_module("ap", Path("/bin/true"), Path("w.py"), out, out,
                           "test_sample", None, 10, 1024, (), out)
        self.assertEqual(captured["env"].get("PYTHONNOUSERSITE"), "1")

    def test_read_scope_accepts_dotted_doctest_ids(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "scope.txt"
            path.write_text(
                "exclude decimal.Context C _decimal docstring doctest.\n"
                "retest test.test_sample.Case.test_ok Behavioral test.\n"
            )
            rules = read_scope(path)
            self.assertEqual(rules["exclude"], ["decimal.Context"])
            self.assertEqual(rules["retest"], ["test.test_sample.Case.test_ok"])

            bad = Path(directory) / "bad.txt"
            bad.write_text("exclude nodot Missing dot.\n")
            with self.assertRaises(ValueError):
                read_scope(bad)

    def test_named_modules_and_memory_overrides(self):
        self.assertIn("test_runpy", NAMED_MODULES)
        self.assertIn("test_monitoring", NAMED_MODULES)
        self.assertIn("test_patma", NAMED_MODULES)
        self.assertIn("test_extcall", NAMED_MODULES)
        self.assertEqual(
            module_memory_bytes("test_tracemalloc", 3_000_000),
            MEMORY_KIB_OVERRIDES["test_tracemalloc"] * 1024,
        )
        self.assertEqual(
            module_memory_bytes("test_math", 3_000_000),
            3_000_000 * 1024,
        )

    def test_module_timeout_seconds(self):
        self.assertEqual(
            module_timeout_seconds("files", "test_regrtest", 90, 300, 300),
            300,
        )
        self.assertEqual(
            module_timeout_seconds("files", "test_int", 90, 300, 300),
            90,
        )
        self.assertEqual(
            module_timeout_seconds("files", "test_zipfile64", 90, 300, 400),
            400,
        )


class SourceProbeTests(unittest.TestCase):
    def setUp(self):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        self.root = Path(directory)
        (self.root / "Makefile").write_text("CPYTHON_TESTS = test_sample\n\n")
        cache = self.root / "tests/cpython/__pycache__"
        cache.mkdir(parents=True)
        (cache / "test_sample.cpython-312.pyc").touch()
        self.floor = self.root / "tests/cpython_source_floor.txt"
        self.floor.write_text("test_sample\n")
        self.interpreter = self.root / "fake interpreter"
        self.interpreter.write_text(
            '#!/bin/bash\n'
            'case "$1" in\n'
            '    *.pyc) printf "Ran 1 test in 0.001s\\nOK\\n"; exit "$ORACLE_STATUS" ;;\n'
            '    *.py) printf "Ran 1 test in 0.002s\\nOK\\n"; exit "$SOURCE_STATUS" ;;\n'
            'esac\n'
        )
        self.interpreter.chmod(0o700)

    def run_probe(self, *, oracle=0, source=0, record=False):
        probe = Path(__file__).with_name("cpython_source_probe.sh").resolve()
        command = ["bash", probe]
        if record:
            command.append("--record")
        return subprocess.run(
            command, cwd=self.root, capture_output=True,
            text=True, check=False, timeout=10,
            env=dict(os.environ, APYTHON=str(self.interpreter),
                     ORACLE_STATUS=str(oracle), SOURCE_STATUS=str(source)),
        )

    def test_normalizes_successful_output(self):
        result = self.run_probe()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("1 matching", result.stdout)

    def test_failed_oracle_blocks_recording(self):
        result = self.run_probe(oracle=1, record=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn("bytecode oracle exited with status 1", result.stdout)
        self.assertEqual(self.floor.read_text(), "test_sample\n")

    def test_failed_source_does_not_match_successful_output(self):
        result = self.run_probe(source=1)
        self.assertEqual(result.returncode, 1)
        self.assertIn("REGRESSED", result.stdout)

    def test_timeout_or_signal_blocks_recording_outside_floor(self):
        self.floor.write_text("# No passing tests yet\n")
        for status, verdict in [(124, "timed out: test_sample"), (139, "crashed: test_sample")]:
            with self.subTest(status=status):
                result = self.run_probe(source=status, record=True)
                self.assertEqual(result.returncode, 1)
                self.assertIn(verdict, result.stdout)
                self.assertEqual(self.floor.read_text(), "# No passing tests yet\n")


if __name__ == "__main__":
    unittest.main()
