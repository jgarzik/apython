"""Host-side tests for the conformance report. Run with python3."""

import contextlib
import io
import json
import unittest

from conformance import MEMORY_KIB_OVERRIDES, NAMED_MODULES, module_memory_bytes, read_outcomes, report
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
