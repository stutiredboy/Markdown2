"""Exercise the GUI partition and failure handling without a desktop."""
import contextlib
import io
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import textwrap
import unittest


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Scripts"))
from check_test_skips import load_manifest, main as check_skips
from gui_test_partition import CODE, LINK, PARTS, SAMPLES, plan, verify


OTHER = "MD2CoreTests.ExampleTests/testOther"


def case_event(test_id, state):
    return f"Test Case '-[{test_id.replace('/', ' ')}]' {state}."


def transcript(test_id, samples=(), state="passed"):
    lines = ["Test Suite 'Selected tests' started.", case_event(test_id, "started")]
    for sample in samples:
        for stage in ("planned", "acquiredHosted", "dispatched", "verified"):
            lines.append(f"MD2_PREVIEW sample={sample} intent=hosted stage={stage}")
        lines.append(f"MD2_PREVIEW_CLOSE sample={sample} verified=true")
    return "\n".join(lines + [
        case_event(test_id, state), f"Test Suite 'Selected tests' {state if state == 'failed' else 'passed'}.",
        f"Executed 1 test, with {int(state == 'failed')} failures (0 unexpected)",
    ]) + "\n"


class GUIPartitionTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        contexts = contextlib.ExitStack()
        self.addCleanup(contexts.close)
        contexts.enter_context(contextlib.redirect_stdout(io.StringIO()))
        self.all = self.directory / "all.txt"
        self.all.write_text(f"{OTHER}\n{CODE}\n{LINK}\n", encoding="utf-8")
        self.plans = {part: self.directory / f"{part}.txt" for part in PARTS}
        self.log = self.directory / "gui-tests.log"
        self.workflow = (ROOT / ".github/workflows/verify.yml").read_text(encoding="utf-8")

    def plan_all(self):
        for part, path in self.plans.items():
            self.assertEqual(plan(part, self.all, path), 0)

    def verify_one(self, part, log):
        self.log.write_text(log, encoding="utf-8")
        return verify(part, self.plans[part], self.log)

    def test_plan_covers_every_discovered_method_once(self):
        self.plan_all()
        self.assertEqual([load_manifest(self.plans[part]) for part in PARTS], [{OTHER}, {LINK}, {CODE}])
        for invalid in (f"{LINK}\n{CODE}\n", f"{OTHER}\n{LINK}\n", f"{OTHER}\n{LINK}\n{CODE}\n{CODE}\n", ""):
            self.all.write_text(invalid, encoding="utf-8")
            with self.assertRaises(ValueError):
                plan("gui-tests", self.all, self.plans["gui-tests"])

    def test_failed_copy_does_not_invalidate_the_other_logs(self):
        self.plan_all()
        outcomes = []
        for part, test_id in zip(PARTS, (OTHER, LINK, CODE)):
            state = "failed" if test_id == LINK else "passed"
            try:
                outcomes.append(self.verify_one(part, transcript(test_id, SAMPLES.get(part, ()), state)))
            except ValueError:
                outcomes.append(1)
        self.assertEqual(outcomes, [0, 1, 0])
        self.assertNotEqual(max(outcomes), 0)
        self.assertEqual(self.verify_one("gui-copy-link", transcript(LINK, SAMPLES["gui-copy-link"])), 0)

    def test_duplicate_replaced_missing_and_nested_cases(self):
        self.plan_all()
        ordinary = transcript(OTHER)
        start = case_event(OTHER, "started")
        end = case_event(OTHER, "passed")
        nested = ordinary.replace(f"{start}\n", f"{start}\n{transcript(LINK)}")
        self.assertEqual(self.verify_one("gui-tests", nested), 0)
        for invalid in (
            ordinary.replace(start, f"{start}\n{start}"),
            ordinary.replace(end, f"{end}\n{end}"),
            transcript(LINK),
            ordinary.replace(end, ""),
            ordinary + ordinary,
        ):
            with self.assertRaises(ValueError):
                self.verify_one("gui-tests", invalid)

    def test_rejects_incomplete_copy_evidence_and_unallowlisted_skip(self):
        self.plan_all()
        good = transcript(LINK, SAMPLES["gui-copy-link"])
        close = "MD2_PREVIEW_CLOSE sample=bare verified=true"
        planned = "MD2_PREVIEW sample=bare intent=hosted stage=planned"
        for invalid in (
            good.replace(close, ""),
            good.replace(close, f"{close}\n{close}"),
            good.replace(planned, "MD2_PREVIEW sample=bare intent=hosted stage=stop-incomplete"),
            good.replace(planned, "MD2_PREVIEW sample=code intent=hosted stage=planned"),
            transcript(LINK, SAMPLES["gui-copy-link"], "skipped"),
        ):
            with self.assertRaises(ValueError):
                self.verify_one("gui-copy-link", invalid)
        self.assertEqual(self.verify_one("gui-tests", transcript(OTHER, state="skipped")), 0)
        allowlist = self.directory / "allowed.txt"
        allowlist.write_text("", encoding="utf-8")
        self.assertEqual(check_skips(self.log, allowlist, self.plans["gui-tests"]), 1)

    def test_workflow_scope_and_artifact_dependencies(self):
        self.assertIn("      fail-fast: false\n      matrix:\n", self.workflow)
        self.assertIn(
            """fromJSON((github.event_name == 'pull_request' && github.repository == 'stutiredboy/Markdown2' """
            """&& github.ref == 'refs/pull/109/merge') && '["gui-tests","gui-copy-link","gui-copy-code"]' || '["all"]')""",
            self.workflow,
        )
        gui = self.workflow.split("\n  gui-tests:", 1)[1].split("\n  artifact-handoff:", 1)[0]
        self.assertNotIn("continue-on-error:", gui)
        self.assertIn("MD2_GUI_PART: ${{ matrix.part }}", gui)
        self.assertIn("if: ${{ matrix.part == 'all' || matrix.part == 'gui-tests' }}", gui)
        self.assertIn("if: ${{ !cancelled() && (steps.gui-run.outcome == 'success' || steps.gui-run.outcome == 'failure') }}", gui)
        self.assertIn("  artifact-handoff:\n    needs: [build-test-package, gui-tests]", self.workflow)
        self.assertIn("  verify-outputs:\n    needs: verify",
                      (ROOT / ".github/workflows/pr-verify.yml").read_text(encoding="utf-8"))

    def test_workflow_keeps_swift_exit_code_ahead_of_tee(self):
        step = self.workflow.split("        id: gui-run\n", 1)[1].split("\n      # A skipped GUI test", 1)[0]
        script = textwrap.dedent(step.split("        run: |\n", 1)[1])
        stub = """
swift() {
    if [[ "$2" == list ]]; then return 0; fi
    printf '%s\\n' "$@" > "$RUNNER_TEMP/swift-args"
    return "$SWIFT_STATUS"
}
tee() { cat >/dev/null; return "$TEE_STATUS"; }
python3() { return 0; }
"""
        for part, event, args in (
            ("all", "push", []),
            ("gui-tests", "pull_request", [
                "--skip", "^" + LINK.replace(".", "[.]") + "$",
                "--skip", "^" + CODE.replace(".", "[.]") + "$",
            ]),
        ):
            for swift_status, tee_status, expected in [(0, 0, 0), (0, 29, 29), (17, 0, 17), (17, 29, 17)]:
                with self.subTest(part=part, swift=swift_status, tee=tee_status):
                    result = subprocess.run(
                        ["bash", "-ec", stub + script], capture_output=True, text=True,
                        env={**os.environ, "MD2_GUI_PART": part, "GITHUB_EVENT_NAME": event,
                             "GITHUB_REPOSITORY": "stutiredboy/Markdown2", "GITHUB_REF": "refs/pull/109/merge",
                             "RUNNER_TEMP": str(self.directory), "SWIFT_STATUS": str(swift_status),
                             "TEE_STATUS": str(tee_status)},
                    )
                    self.assertEqual(result.returncode, expected, result.stderr)
                    self.assertEqual((self.directory / "swift-args").read_text().splitlines(),
                                     ["test", "--disable-swift-testing", *args])
