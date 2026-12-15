from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
CHECK = ROOT / "Scripts/check_test_skips.py"
TEST = "MD2CoreTests.Example/testOne"


def case(state="passed", reason=None):
    lines = ["Test Case '-[MD2CoreTests.Example testOne]' started."]
    if reason is not None:
        lines.append(f"/tmp/Test.swift:20: -[MD2CoreTests.Example testOne] : Test skipped - {reason}")
    lines.append(f"Test Case '-[MD2CoreTests.Example testOne]' {state} (0.001 seconds).")
    return "\n".join(lines)


def run_log(body, *, name="All tests", total=1, failures=0, skipped=0, finish=True):
    status = "failed" if failures else "passed"
    text = f"Test Suite '{name}' started at 2026-12-12.\n{body}\n"
    if finish:
        counts = f"{skipped} tests skipped and " if skipped else ""
        text += f"Test Suite '{name}' {status} at 2026-12-12.\n    Executed {total} test, with {counts}{failures} failures in 0.001 seconds\n"
    return text


class CheckTestSkips(unittest.TestCase):
    def check(self, log, allow="", expected=None):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            evidence = directory / "test.log"
            rules = directory / "allow"
            manifest = directory / "expected"
            evidence.write_text(log)
            rules.write_text(allow)
            arguments = [sys.executable, str(CHECK), str(evidence), str(rules)]
            if expected is not None:
                manifest.write_text(expected)
                arguments += ["--expected-tests", str(manifest)]
            return subprocess.run(arguments, text=True, capture_output=True, check=False)

    def test_accepts_complete_legacy_and_filtered_rounds(self):
        self.assertEqual(self.check(run_log(case())).returncode, 0)
        selected = run_log(case(), name="Selected tests")
        self.assertEqual(self.check(selected, expected=f"{TEST}\n").returncode, 0)

    def test_invalid_or_incomplete_rounds_are_rejected(self):
        zero = run_log("", total=0)
        nested = run_log(run_log(case()), total=0)
        for log in [zero, nested, "Executed 1 test, with 0 failures\n",
                    run_log(case(), finish=False), run_log(case()) + zero]:
            with self.subTest(log=log):
                result = self.check(log)
                self.assertEqual(result.returncode, 1)
                self.assertNotIn("Traceback", result.stderr)
        self.assertIn("executed 0 tests", self.check(zero).stdout)

    def test_nested_host_cannot_replace_parent_failure(self):
        old = run_log(case(), name="Selected tests")
        failure = case("failed", "same setup") + "\n" + old
        result = self.check(run_log(failure, failures=1, skipped=1), f"{TEST} | same\n")
        self.assertEqual(result.returncode, 1)
        self.assertIn("failed round", result.stdout)
        self.assertIn("1 skipped, 1 expected", result.stdout)

    def test_manifest_rejects_missing_duplicate_and_unexpected_ids(self):
        for manifest in ["", f"{TEST}\n{TEST}\n", "MD2CoreTests.Example/testOther\n", f"{TEST}\nMD2CoreTests.Example/testOther\n"]:
            with self.subTest(manifest=manifest):
                self.assertEqual(self.check(run_log(case()), expected=manifest).returncode, 1)

    def test_every_skip_reason_must_match(self):
        allow = f"{TEST} | Optional resource\n"
        accepted = run_log(case("skipped", "Optional resource (details)"), skipped=1)
        self.assertEqual(self.check(accepted, allow).returncode, 0)
        for reason in [None, "Requires Accessibility trust", "Other reason"]:
            rejected = run_log(case("skipped", reason), skipped=1)
            result = self.check(accepted + rejected, allow)
            self.assertEqual(result.returncode, 1)
            self.assertIn("Unexpected skips", result.stdout)
