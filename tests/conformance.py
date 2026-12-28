"""Run matched CPython file and package suites and report strict conformance."""

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parent.parent
WORKER = ROOT / "tests" / "conformance_worker.py"
SCOPE = ROOT / "tests" / "conformance_scope.txt"

# File suites that must be loaded by module name (via unittest discovery)
# rather than executed as __main__ scripts: test_runpy's recursive __main__
# test loops when Lib/test is placed first on sys.path, and the others have
# no `if __name__ == "__main__": unittest.main()` entry point.
NAMED_MODULES = frozenset({
    "test_extcall",
    "test_metaclass",
    "test_monitoring",
    "test_patma",
    "test_runpy",
    "test_tabnanny",
    "test_type_aliases",
    "test_type_annotations",
    "test_type_params",
    "test_unpack",
    "test_unpack_ex",
    "test_xml_dom_xmlbuilder",
})

# Per-module virtual address-space overrides (KiB), applied symmetrically to
# both interpreters: CPython's tracemalloc race tests abort at 3 GiB and its
# multiprocessing circular-import test in test_importlib can hang at 3 GiB.
MEMORY_KIB_OVERRIDES = {
    "test_importlib": 6 * 1024 * 1024,
    "test_mmap": 6 * 1024 * 1024,
    "test_tracemalloc": 6 * 1024 * 1024,
}


def module_memory_bytes(name, default_kib):
    return max(default_kib, MEMORY_KIB_OVERRIDES.get(name, 0)) * 1024


# File suites that spawn large numbers of child interpreters and need the
# package-suite timeout budget under parallel sweeps.
SLOW_FILE_SUITES = frozenset({"test_regrtest"})


def module_timeout_seconds(suite, name, file_timeout, package_timeout=None,
                           zip64_timeout=None):
    if name == "test_zipfile64" and zip64_timeout is not None:
        return zip64_timeout
    if suite != "files" or name in SLOW_FILE_SUITES:
        if package_timeout is not None:
            return max(file_timeout, package_timeout)
    return file_timeout


def read_scope(path):
    rules = {"exclude": [], "retest": []}
    for number, line in enumerate(path.read_text().splitlines(), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        fields = line.split(maxsplit=2)
        if (len(fields) != 3 or fields[0] not in rules
                or "." not in fields[1]):
            raise ValueError(f"{path}:{number}: expected action, test ID, and rationale")
        action, name, _ = fields
        rules[action].append(name)
    return rules


def matches(name, patterns):
    return any(name.startswith(pattern[:-1]) if pattern.endswith(".*")
               else name == pattern for pattern in patterns)


def read_outcomes(events, returncode):
    # A test may succeed after reporting a skipped subtest, or report more
    # than one error. Only IDs with exclusively successful outcomes count.
    passed = set()
    missed = set()
    skips = {}
    done = False
    import_error = False
    for outcome, test, reason in events:
        if outcome == "done":
            done = True
        elif outcome == "import" or test.startswith("unittest.loader._FailedTest."):
            import_error = True
        elif outcome == "pass":
            passed.add(test)
        else:
            missed.add(test)
            if outcome == "skip":
                skips[test] = reason
    if returncode is None:
        status = "HANG"
    elif returncode < 0:
        status = "SIGNAL " + signal.Signals(-returncode).name
    elif import_error:
        status = "IMPORT"
    elif not done and returncode:
        status = "ERROR"
    elif skips and not passed and missed == skips.keys():
        status = "SKIP"
    elif not passed and not missed:
        status = "NO RESULTS"
    elif not done:
        status = "INCOMPLETE"
    else:
        status = "COMPLETE"
    if not done or returncode not in (0, 1):
        passed.clear()
    return status, passed - missed, skips


def run_module(side, binary, worker, lib, output, module, source, timeout, limit,
               retests, pycache):
    label = side + "-" + module
    event_path = output / (label + ".jsonl")
    event_path.unlink(missing_ok=True)
    env = os.environ.copy()
    env.update(
        PYTHONPATH=str(lib),
        PYTHONDONTWRITEBYTECODE="1",
        PYTHONNOUSERSITE="1",
        # Isolate pycache lookups to an empty directory so stale *.apython-312.pyc
        # files inside CPython's Lib/ never shadow the current compiler.
        PYTHONPYCACHEPREFIX=str(pycache),
    )
    # Children inherit the address limit. Keep each test in its own session
    # so even a forked child that outlives the test can be reaped on timeout.
    command = [
        "prlimit", "--core=0", "--as=" + str(limit), "--", binary, worker,
        "test." + module, source or "", event_path, *retests,
    ]
    with tempfile.TemporaryDirectory(prefix=label + "-", dir=output) as cwd:
        with (output / (label + ".log")).open("wb") as log:
            with subprocess.Popen(
                command, cwd=cwd, env=env, stdout=log, stderr=log,
                start_new_session=True,
            ) as child:
                try:
                    returncode = child.wait(timeout=timeout)
                except subprocess.TimeoutExpired:
                    returncode = None
                finally:
                    try:
                        os.killpg(child.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass

    # A fatal exit can cut a write short. The missing completion marker
    # prevents any results from that run contributing to the score.
    events = []
    if event_path.exists():
        with event_path.open(encoding="utf-8", errors="replace") as stream:
            for line in stream:
                if line.endswith("\n"):
                    events.append(json.loads(line))
    return read_outcomes(events, returncode)


def report(results, exclusions=()):
    totals = {"files": [0, 0, 0, 0], "packages": [0, 0, 0, 0]}
    reasons = Counter()
    breakdown = {
        "crashes": [],
        "timeouts": [],
        "module_errors": [],
        "behavioral": [],
        "skips": 0,
        "excluded": 0,
    }
    for suite, module, ap, cp in results:
        ap_status, ap_passed, ap_skips = ap
        cp_status, cp_passed, _ = cp
        numerator = len(ap_passed & cp_passed)
        denominator = len(cp_passed)
        in_scope = {test for test in cp_passed if not matches(test, exclusions)}
        mission_passed = len(in_scope & ap_passed)
        for index, count in enumerate((numerator, denominator, mission_passed, len(in_scope))):
            totals[suite][index] += count
        breakdown["excluded"] += denominator - len(in_scope)
        missed_in_scope = in_scope - ap_passed
        if missed_in_scope:
            if ap_status.startswith("SIGNAL "):
                breakdown["crashes"].append((module, ap_status, len(missed_in_scope)))
            elif ap_status == "HANG":
                breakdown["timeouts"].append((module, ap_status, len(missed_in_scope)))
            elif ap_status in ("IMPORT", "ERROR", "INCOMPLETE", "NO RESULTS"):
                breakdown["module_errors"].append((module, ap_status, len(missed_in_scope)))
            else:
                module_skip = ap_skips.get("test." + module)
                behavioral_count = 0
                for test in missed_in_scope:
                    reason = ap_skips.get(test, module_skip)
                    if reason is not None:
                        reasons[reason] += 1
                        breakdown["skips"] += 1
                    else:
                        behavioral_count += 1
                if behavioral_count:
                    breakdown["behavioral"].append((module, behavioral_count))
        print(f"{module:40} {numerator:5}/{denominator:<5} "
              f"ap {ap_status:<15} cp {cp_status}"
              + (f"  mission {mission_passed}/{len(in_scope)}"
                 if denominator != len(in_scope) else ""))
    totals["combined"] = [sum(counts) for counts in zip(*totals.values())]
    for suite, (passed, control, mission_passed, mission_control) in totals.items():
        percent = f"{passed / control:.2%}" if control else "unavailable"
        mission = f"{mission_passed / mission_control:.2%}" if mission_control else "unavailable"
        print(f"{suite}: {passed}/{control} ({percent}) full, "
              f"{mission_passed}/{mission_control} ({mission}) mission")
    crash_tests = sum(n for _, _, n in breakdown["crashes"])
    timeout_tests = sum(n for _, _, n in breakdown["timeouts"])
    error_tests = sum(n for _, _, n in breakdown["module_errors"])
    behavioral_tests = sum(n for _, n in breakdown["behavioral"])
    print("breakdown: "
          f"crashes={crash_tests} ({len(breakdown['crashes'])} modules), "
          f"timeouts={timeout_tests} ({len(breakdown['timeouts'])} modules), "
          f"module_errors={error_tests} ({len(breakdown['module_errors'])} modules), "
          f"behavioral={behavioral_tests} ({len(breakdown['behavioral'])} modules), "
          f"skips={breakdown['skips']}, "
          f"excluded={breakdown['excluded']}")
    for label, key in (("crashes", "crashes"), ("timeouts", "timeouts"),
                       ("module errors", "module_errors")):
        if breakdown[key]:
            print(f"apython {label}:")
            for module, status, count in breakdown[key]:
                print(f"  {count:5} {module} ({status})")
    if breakdown["behavioral"]:
        print("apython behavioral failures (in-scope, non-skip):")
        for module, count in sorted(breakdown["behavioral"],
                                    key=lambda row: (-row[1], row[0])):
            print(f"  {count:5} {module}")
    if reasons:
        print("apython skip reasons among CPython passes:")
        for reason, count in sorted(reasons.items(), key=lambda row: (-row[1], row[0])):
            print(f"  {count:5} {reason}")


def sweep(args, modules, output, scope):
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="prefix-", dir=output) as temporary:
        prefix = Path(temporary)
        apython = prefix / "apython"
        shutil.copy2(args.apython, apython)
        worker = prefix / WORKER.name
        shutil.copy2(WORKER, worker)
        # Populate prefix/lib as a real directory of symlinks (excluding
        # __pycache__) so isolated (-I) test subprocesses that ignore
        # PYTHONPYCACHEPREFIX never write ephemeral temp paths into ROOT/lib/__pycache__.
        prefix_lib = prefix / "lib"
        prefix_lib.mkdir()
        for entry in (ROOT / "lib").iterdir():
            if entry.name == "__pycache__":
                continue
            (prefix_lib / entry.name).symlink_to(
                entry, target_is_directory=entry.is_dir()
            )
        (prefix / "stdlib").symlink_to(args.lib, target_is_directory=True)
        (prefix / "build").symlink_to(ROOT / "build", target_is_directory=True)
        pycache = prefix / "pycache"
        pycache.mkdir()

        def run_pair(name, source, timeout, limit):
            # Keep apython and CPython out of the same test module concurrently
            # so shared cached test data (e.g. open_urlresource in test_unicodedata)
            # cannot be written by both sides at once.
            ap = run_module("ap", apython, worker, args.lib, output,
                            name, source, timeout, limit, scope["retest"], pycache)
            cp = run_module("cp", args.cpython, worker, args.lib, output,
                            name, source, timeout, limit, (), pycache)
            return ap, cp

        jobs = {}
        with ThreadPoolExecutor(max_workers=args.jobs) as pool:
            for suite, name, source in modules:
                timeout = module_timeout_seconds(
                    suite, name, args.file_timeout,
                    getattr(args, "package_timeout", None),
                    getattr(args, "zip64_timeout", None))
                limit = module_memory_bytes(name, args.memory_kib)
                jobs[name] = pool.submit(run_pair, name, source, timeout, limit)
            report(((suite, name, *jobs[name].result())
                    for suite, name, _ in modules), scope["exclude"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("modules", nargs="*", help="optional test module names")
    parser.add_argument("--apython", type=Path, default=ROOT / "apython")
    parser.add_argument("--lib", type=Path, default=os.environ.get(
        "CPYTHON_LIB", Path(os.environ.get("CPYTHON_BASE", Path.home() / "tmp")) / "repo/cpython/Lib"))
    parser.add_argument("--cpython", type=Path, default=os.environ.get(
        "CPYTHON_BIN", Path(os.environ.get("CPYTHON_BASE", Path.home() / "tmp")) / "cpython-build/python"))
    parser.add_argument("--output", type=Path, help="keep per-module logs and events here")
    parser.add_argument("--jobs", type=int, default=6)
    parser.add_argument("--file-timeout", type=int, default=90)
    parser.add_argument("--package-timeout", type=int, default=300)
    parser.add_argument("--zip64-timeout", type=int, default=300,
                        help="time limit for the multi-gigabyte ZIP64 suite")
    parser.add_argument("--memory-kib", type=int, default=3_000_000)
    args = parser.parse_args()
    if min(args.jobs, args.file_timeout, args.package_timeout,
           args.zip64_timeout, args.memory_kib) < 1:
        parser.error("job, timeout, and memory limits must be positive")
    args.lib = args.lib.resolve()
    args.cpython = args.cpython.resolve()
    testdir = args.lib / "test"
    modules = []
    for path in sorted(testdir.glob("test_*")):
        if path.suffix == ".py":
            source = None if path.stem in NAMED_MODULES else path
            modules.append(("files", path.stem, source))
        elif (path / "__init__.py").is_file():
            modules.append(("packages", path.name, None))
    requested = set(args.modules)
    if requested:
        unknown = requested - {name for _, name, _ in modules}
        if unknown:
            parser.error("unknown test modules: " + ", ".join(sorted(unknown)))
        modules = [module for module in modules if module[1] in requested]
    if not modules:
        parser.error(f"no tests in {testdir}")
    if not all(os.access(path, os.X_OK) for path in (args.apython, args.cpython)):
        parser.error("set --apython and --cpython to built interpreters")
    version = subprocess.check_output([args.cpython, "--version"], text=True)
    tag = (ROOT / "stdlib" / "VENDORED").read_text().splitlines()[0]
    if version.strip() != tag.replace("CPython v", "Python "):
        parser.error(f"{args.cpython} does not match vendored {tag}")
    patchlevel = args.lib.parent / "Include" / "patchlevel.h"
    if not patchlevel.is_file():
        parser.error(f"could not read reference version from {patchlevel}")
    ref_version = patchlevel.read_text()
    control_version = version.split()[1]
    if not any(line.split()[-1] == '"' + control_version + '"'
               for line in ref_version.splitlines()
               if line.startswith("#define PY_VERSION ")):
        parser.error(f"{args.lib} does not match CPython {control_version}")
    scope = read_scope(SCOPE)
    if args.output:
        sweep(args, modules, args.output.resolve(), scope)
    else:
        with tempfile.TemporaryDirectory(prefix="apython-conformance-") as temporary:
            sweep(args, modules, Path(temporary), scope)


if __name__ == "__main__":
    main()
