"""Host-side tests for the conformance report. Run with python3."""

import contextlib
import doctest
import io
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from conformance import (
    MEMORY_KIB_OVERRIDES, NAMED_MODULES, matches, module_memory_bytes,
    read_outcomes, report, sweep,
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

    def test_named_modules_and_memory_overrides(self):
        self.assertIn("test_runpy", NAMED_MODULES)
        self.assertIn("test_monitoring", NAMED_MODULES)
        self.assertEqual(
            module_memory_bytes("test_tracemalloc", 3_000_000),
            MEMORY_KIB_OVERRIDES["test_tracemalloc"] * 1024,
        )
        self.assertEqual(
            module_memory_bytes("test_math", 3_000_000),
            3_000_000 * 1024,
        )


if __name__ == "__main__":
    unittest.main()
