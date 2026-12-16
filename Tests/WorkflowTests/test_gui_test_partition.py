"""Exercise the PR 109 matrix with synthetic manifests, logs and shell commands."""
from collections import Counter
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from tempfile import TemporaryDirectory
import textwrap
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Scripts"))
from check_test_skips import load_manifest, main as check_skips
import gui_test_partition as partition


PARTS = (
    "gui-tests", "gui-copy-link", "gui-copy-code", "gui-paste-menu", "gui-paste-source", "gui-paste-table",
    "gui-find-close", "gui-iframe", "gui-scroll-audit",
)
OTHER = "MD2CoreTests.ExampleTests/testOther"
PDF = "MD2CoreTests.PDFExportEndToEndVerification/testExportProvidedMarkdownPath"
PINYIN = "MD2CoreTests.RecentDocumentsMenuGUITests/testPinyinCompositionCommitsWithSpaceAndReturn"
REASONS = {PDF: "Set MD2_VERIFY_PDF_SOURCE and MD2_VERIFY_PDF_OUTPUT",
           PINYIN: "Enable Simplified Chinese Pinyin"}
PASTE_COUNTS = {"gui-paste-menu": 1, "gui-paste-source": 6, "gui-paste-table": 1}
SAMPLES = {"gui-copy-link": ("bare", "link"), "gui-copy-code": ("code",)}


def case_event(test_id, state):
    return f"Test Case '-[{test_id.replace('/', ' ')}]' {state}."


def paste_lines(test_id, operations):
    method = test_id.split("/")[1] + "()"
    write = ["writeBefore", "cleared", "writeAfter", "consumeBefore", "consumeAfter"]
    restore = ["restoreBefore", "restoreCleared", "restoreAfter", "teardown"]
    return [
        "MD2_NATIVE phase=setup cleanGuardDomain=true",
        f"MD2_CLIPBOARD method={method} phase=entry result=equal",
        "MD2_NATIVE phase=launch bundleMatches=true binaryMatches=true live=true",
        "MD2_NATIVE phase=edit first=none windows=yes",
        *[f"MD2_CLIPBOARD method={method} phase={stage} result=equal" for stage in write * operations + restore],
        "MD2_NATIVE phase=teardown exited=true temporaryRootRemoved=true cleanGuardDomain=true",
        "MD2_CLIPBOARD method=recentDocumentsTeardown phase=hostClose result=equal",
    ]


def transcript(names, part="gui-tests", *, failed=None, skip=None):
    skip = skip or {}
    lines = ["Test Suite 'Selected tests' started."]
    for test in sorted(names):
        lines.append(case_event(test, "started"))
        if part in PASTE_COUNTS:
            lines.extend(paste_lines(test, PASTE_COUNTS[part]))
        for sample in SAMPLES.get(part, ()):
            for stage in ("planned", "acquiredHosted", "dispatched", "verified"):
                lines.append(f"MD2_PREVIEW sample={sample} intent=hosted stage={stage}")
            lines.append(f"MD2_PREVIEW_CLOSE sample={sample} verified=true")
        state = "failed" if test == failed else "skipped" if test in skip else "passed"
        if test in skip:
            lines.append(f"fixture.swift:1: -[{test.replace('/', ' ')}] : Test skipped - {skip[test]}")
        lines.append(case_event(test, state))
    end = "failed" if failed else "passed"
    return "\n".join(lines + [f"Test Suite 'Selected tests' {end}.",
                              f"Executed {len(names)} tests, with {int(failed is not None)} failures (0 unexpected)"]) + "\n"


class GUIPartitionTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name).resolve()
        contexts = contextlib.ExitStack()
        self.addCleanup(contexts.close)
        contexts.enter_context(contextlib.redirect_stdout(io.StringIO()))
        self.names = {OTHER, PDF, PINYIN, *partition.ISOLATED.values()}
        self.all = self.directory / "all.txt"
        self.all.write_text(partition.manifest_text(self.names), encoding="utf-8")
        self.baseline = hashlib.sha256(self.all.read_bytes()).hexdigest()
        self.plans = {part: self.directory / f"{part}.txt" for part in PARTS}
        self.patterns = {part: self.directory / f"{part}.rx" for part in PARTS}
        self.log = self.directory / "gui-tests.log"
        self.workflow = (ROOT / ".github/workflows/verify.yml").read_text(encoding="utf-8")
        self.gui = self.workflow.split("\n  gui-tests:", 1)[1].split("\n  artifact-handoff:", 1)[0]

    def plan_all(self):
        with patch.object(partition, "BASELINE", self.baseline):
            for part in PARTS:
                self.assertEqual(partition.plan(part, self.all, self.plans[part], self.patterns[part]), 0)

    def verify_one(self, part, log):
        self.log.write_text(log, encoding="utf-8")
        with patch.object(partition, "BASELINE", self.baseline):
            return partition.verify(part, self.plans[part], self.log, self.all)

    def good(self, part):
        return transcript(load_manifest(self.plans[part]), part, skip=REASONS if part == "gui-tests" else {})

    def test_plan_covers_every_discovered_method_once(self):
        self.plan_all()
        union = Counter()
        for part in PARTS:
            with self.subTest(part=part):
                wanted = load_manifest(self.plans[part])
                rules = self.patterns[part].read_text().splitlines()
                excluded = part == "gui-tests"
                self.assertEqual(len(rules), 8 if excluded else 1)
                self.assertTrue(all(rule.startswith("^MD2CoreTests[.]") and rule.endswith("$") for rule in rules))
                matches = {name for name in self.names if any(re.search(rule, name) for rule in rules) != excluded}
                self.assertEqual(matches, wanted)
                union.update(wanted)
        self.assertEqual(union, Counter(self.names))
        with self.assertRaisesRegex(ValueError, "complete XCTest manifest"):
            partition.plan("gui-tests", self.all, self.plans["gui-tests"])

    def test_manifest_rejects_absent_duplicate_and_equal_count_replacement(self):
        target = partition.ISOLATED["gui-paste-source"]
        for names in (self.names - {target}, self.names - {target} | {target + "Changed"}):
            with self.assertRaises(ValueError):
                partition.selection("gui-tests", names)
        for manifest in ("", "bad-id\n", self.all.read_text() + f"{target}\n"):
            self.all.write_text(manifest, encoding="utf-8")
            with self.assertRaises(ValueError):
                load_manifest(self.all)
        duplicate = {**partition.ISOLATED, "gui-paste-source": partition.ISOLATED["gui-paste-table"]}
        with patch.object(partition, "ISOLATED", duplicate), self.assertRaises(ValueError):
            partition.selection("gui-tests", self.names)

    def test_individual_failures_leave_eight_valid_logs_and_block_handoff(self):
        self.plan_all()
        for failing in PARTS:
            with self.subTest(failing=failing):
                outcomes = {}
                for part in PARTS:
                    names = load_manifest(self.plans[part])
                    if part == failing:
                        bad = transcript(names, part, failed=sorted(names)[0])
                        with self.assertRaises(ValueError):
                            self.verify_one(part, bad + self.good(part))
                        outcomes[part] = False
                    else:
                        outcomes[part] = self.verify_one(part, self.good(part)) == 0
                self.assertEqual(sum(outcomes.values()), 8)
                self.assertFalse(all(outcomes.values()))

    def test_duplicate_replaced_missing_and_nested_cases(self):
        self.plan_all()
        part = "gui-find-close"
        name = partition.ISOLATED[part]
        good = self.good(part)
        start, end = case_event(name, "started"), case_event(name, "passed")
        inner = transcript({name}, part)
        self.assertEqual(self.verify_one(part, good.replace(start + "\n", start + "\n" + inner)), 0)
        for bad in (
            good.replace(start, f"{start}\n{start}"),
            good.replace(end, f"{end}\n{end}"),
            transcript({OTHER}, part),
            good.replace(start, ""),
            good.replace(end, ""),
            good.replace(end, inner),
            good + good,
            "",
        ):
            with self.assertRaises(ValueError):
                self.verify_one(part, bad)

    def test_recomputes_plan_and_rejects_a_shrunken_discovery(self):
        self.plan_all()
        part = "gui-tests"
        smaller = self.names - {PDF, PINYIN}
        self.plans[part].write_text(f"{OTHER}\n", encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "Manifest does not match"):
            self.verify_one(part, transcript({OTHER}))
        self.all.write_text(partition.manifest_text(smaller), encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "complete XCTest manifest"):
            self.verify_one(part, transcript({OTHER}))

    def test_hosted_manual_skip_uses_exact_identity_and_reason(self):
        self.plan_all()
        allowlist = self.directory / "allowed.txt"
        original = (ROOT / ".github/gui-expected-skips.txt").read_text()
        allowlist.write_text("\n".join(line for line in original.splitlines() if "| Pandoc not installed." not in line))
        part = "gui-tests"
        names = load_manifest(self.plans[part])
        for reasons, expected in ((REASONS, 0), ({**REASONS, PDF: "wrong reason"}, 1),
                                  ({**REASONS, OTHER: REASONS[PDF]}, 1), ({}, 0)):
            self.assertEqual(self.verify_one(part, transcript(names, skip=reasons)), 0)
            self.assertEqual(check_skips(self.log, allowlist, self.plans[part]), expected)
        for part in PARTS[1:]:
            name = partition.ISOLATED[part]
            with self.assertRaises(ValueError):
                self.verify_one(part, transcript({name}, part, skip={name: REASONS[PDF]}))

    def test_rejects_incomplete_copy_evidence(self):
        self.plan_all()
        part = "gui-copy-link"
        good = self.good(part)
        close = "MD2_PREVIEW_CLOSE sample=bare verified=true"
        planned = "MD2_PREVIEW sample=bare intent=hosted stage=planned"
        for invalid in (
            good.replace(close, ""),
            good.replace(close, f"{close}\n{close}"),
            good.replace(planned, "MD2_PREVIEW sample=bare intent=hosted stage=stop-incomplete"),
            good.replace(planned, "MD2_PREVIEW sample=code intent=hosted stage=planned"),
        ):
            with self.assertRaises(ValueError):
                self.verify_one(part, invalid)

    def test_paste_lifecycle_must_belong_to_the_outer_case_and_be_complete(self):
        self.plan_all()
        for part in PASTE_COUNTS:
            with self.subTest(part=part):
                case = partition.ISOLATED[part]
                good = self.good(part)
                self.assertEqual(self.verify_one(part, good), 0)
                lines = good.splitlines()
                proof = [line for line in lines if line.startswith("MD2_CLIPBOARD ")
                         or re.match(r"MD2_NATIVE phase=(setup|launch|teardown)\b", line)]
                index = lines.index(proof[0])
                swapped = lines[:]
                swapped[index], swapped[index + 1] = swapped[index + 1], swapped[index]
                bad = ["\n".join(swapped)]
                for line in proof:
                    bad.append(good.replace(line + "\n", "", 1))
                    bad.append(good.replace(line, f"{line}\n{line}", 1))
                bad += [good.replace("result=equal", "result=stopped", 1),
                        good.replace("cleanGuardDomain=true", "cleanGuardDomain=false", 1),
                        good.replace("bundleMatches=true", "bundleMatches=false"),
                        good.replace(case.split("/")[1] + "()", "anotherMethod()"),
                        transcript({case}).replace(case_event(case, "started") + "\n",
                                                   case_event(case, "started") + "\n" + good)]
                for invalid in bad:
                    with self.assertRaises(ValueError):
                        self.verify_one(part, invalid)

    def test_workflow_scope_matrix_and_artifact_dependencies(self):
        expression = re.search(r"""fromJSON\(\((.*?)\) && '(\[.*?\])' \|\| '(\[.*?\])'\)""", self.gui)
        self.assertIsNotNone(expression)
        self.assertEqual(expression[1], "github.event_name == 'pull_request' && github.repository == 'stutiredboy/Markdown2'"
                                       " && github.ref == 'refs/pull/109/merge'")
        parts = json.loads(expression[2])
        self.assertEqual(tuple(parts), PARTS)
        self.assertEqual(tuple(parts), partition.PARTS)
        for i in range(len(parts)):
            for wrong in (parts[:i] + parts[i + 1:], parts[:i] + [parts[i - 1]] + parts[i + 1:]):
                self.assertNotEqual(Counter(wrong), Counter(PARTS))
        self.assertEqual(json.loads(expression[3]), ["all"])
        self.assertIn("fail-fast: false", self.gui)
        self.assertNotIn("continue-on-error:", self.gui)
        self.assertIn("if: ${{ matrix.part != 'all' && matrix.part != 'gui-tests' }}\n        run: swift build --build-tests", self.gui)
        self.assertIn("if: ${{ matrix.part == 'all' || matrix.part == 'gui-tests' }}", self.gui)
        self.assertIn("if: ${{ !cancelled() && (steps.gui-run.outcome == 'success' || steps.gui-run.outcome == 'failure') }}", self.gui)
        handoff = self.workflow.split("\n  artifact-handoff:", 1)[1]
        self.assertTrue(handoff.startswith("\n    needs: [build-test-package, gui-tests]\n    runs-on:"))
        self.assertIn("  verify-outputs:\n    needs: verify", (ROOT / ".github/workflows/pr-verify.yml").read_text())

    def test_shell_arguments_and_pipeline_status_for_all_nine_groups_and_all(self):
        self.plan_all()
        for part in (*PARTS, "all"):
            for swift, tee in ((0, 0), (0, 29), (17, 0), (17, 29)):
                with self.subTest(part=part, swift=swift, tee=tee):
                    result, executed, launch = self.run_step(part, SWIFT_STATUS=str(swift), TEE_STATUS=str(tee))
                    self.assertEqual(result.returncode, swift or tee, result.stderr)
                    flag = "--skip" if part == "gui-tests" else "--filter"
                    patterns = [] if part == "all" else self.patterns[part].read_text().splitlines()
                    self.assertEqual(executed, ["test", "--disable-swift-testing",
                                                *[arg for rule in patterns for arg in (flag, rule)]])
                    if part in SAMPLES:
                        self.assertEqual(launch[-2:], ["swift test --disable-swift-testing --filter " + patterns[0],
                                                       ",".join(SAMPLES[part])])
                    else:
                        self.assertEqual(launch, [])
                    self.assertEqual(list(self.directory.glob("md2-preview-copy-*.lock")), [])

    def test_shell_refuses_wrong_scope_missing_build_plan_and_bad_copy_contract(self):
        self.plan_all()
        bad = (
            ("gui-paste-source", {"GITHUB_REF": "refs/pull/110/merge"}, {}),
            ("all", {"GITHUB_EVENT_NAME": "pull_request", "GITHUB_REF": "refs/pull/109/merge"}, {}),
            ("gui-scroll-audit", {"LIST_STATUS": "1"}, {}),
            ("gui-find-close", {"GUI_EMPTY_LIST": "1"}, {}),
            ("gui-tests", {"GUI_PATTERN_OVERRIDE": ""}, {}),
            ("gui-tests", {"GUI_PATTERN_OVERRIDE": "unanchored"}, {}),
            ("gui-copy-link", {}, {"prepare_hosted_copy bare,link ||": "prepare_hosted_copy code ||"}),
            ("gui-copy-code", {"GUI_MKDIR_STATUS": "1"}, {}),
            ("unknown", {}, {}),
        )
        for part, env, replacements in bad:
            with self.subTest(part=part, env=env, replacements=replacements):
                result, executed, launch = self.run_step(part, replacements=replacements, **env)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertEqual((executed, launch), ([], []))
        for event, ref in (("pull_request", "refs/pull/110/merge"), ("workflow_dispatch", "refs/heads/main"),
                           ("push", "refs/tags/v1.0.0")):
            result, executed, launch = self.run_step("all", GITHUB_EVENT_NAME=event, GITHUB_REF=ref)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(executed, ["test", "--disable-swift-testing"])
            self.assertFalse(launch)

    def run_step(self, part, *, replacements=None, **overrides):
        step = self.gui.split("        id: gui-run\n", 1)[1].split("\n      # A skipped GUI test", 1)[0]
        script = textwrap.dedent(step.split("        run: |\n", 1)[1])
        for source, target in (replacements or {}).items():
            self.assertIn(source, script)
            script = script.replace(source, target)
        stub = r"""
uname() { echo arm64; }
sw_vers() { echo 26.2; }
stat() { echo 501; }
id() { echo 501; }
xcode-select() { echo /toolchain; }
xcrun() { printf '/toolchain/bin/%s\n' "$2"; }
git() {
    case "$1" in
        rev-parse) echo merge ;;
        cat-file) printf 'parent base\nparent head\n\n' ;;
        diff) return 0 ;;
        *) return 99 ;;
    esac
}
mkdir() { [[ "${GUI_MKDIR_STATUS:-0}" == 0 ]] && command mkdir "$@"; }
swift() {
    if [[ "$2" == list ]]; then
        [[ "$*" == 'test list --skip-build --disable-swift-testing' ]] || return 99
        [[ "${GUI_EMPTY_LIST:-0}" == 1 ]] || cat "$FIXTURE_ALL"
        return "${LIST_STATUS:-0}"
    fi
    printf '%s\n' "$@" > "$RUNNER_TEMP/swift-args"
    if [[ -n "$MD2_HOSTED_COPY_LAUNCH" ]]; then
        cat "$MD2_HOSTED_COPY_LAUNCH" > "$RUNNER_TEMP/launch-record"
    fi
    return "$SWIFT_STATUS"
}
tee() { cat >/dev/null; return "$TEE_STATUS"; }
python3() {
    [[ "$1 $2 $3 $6" == "Scripts/gui_test_partition.py plan $MD2_GUI_PART --patterns" ]] || return 99
    cmp -s "$4" "$FIXTURE_ALL" || return 1
    cp "$RUNNER_TEMP/$3.txt" "$5" || return 1
    if [[ -v GUI_PATTERN_OVERRIDE ]]; then
        printf '%s\n' "$GUI_PATTERN_OVERRIDE" > "$7"
    else
        cp "$RUNNER_TEMP/$3.rx" "$7"
    fi
}
"""
        # macOS includes Bash 3.2, so use its parameter-presence test.
        stub = stub.replace("[[ -v GUI_PATTERN_OVERRIDE ]]", '[[ "${GUI_PATTERN_OVERRIDE+x}" == x ]]')
        files = [self.directory / name for name in ("swift-args", "launch-record")]
        for path in files:
            path.unlink(missing_ok=True)
        result = subprocess.run(
            ["bash", "-ec", stub + script], cwd=self.directory, capture_output=True, text=True,
            env={"PATH": os.defpath, "MD2_GUI_PART": part, "GITHUB_EVENT_NAME": "push" if part == "all" else "pull_request",
                 "GITHUB_REPOSITORY": "stutiredboy/Markdown2", "GITHUB_REF": "refs/pull/109/merge",
                 "MD2_RUNNER_ENVIRONMENT": "github-hosted", "MD2_RUNNER_OS": "macOS", "MD2_RUNNER_ARCH": "ARM64",
                 "GITHUB_REPOSITORY_ID": "1260027738", "MD2_PR_NUMBER": "109", "MD2_PR_BASE_ID": "1260027738",
                 "MD2_PR_HEAD_ID": "1260027738", "GITHUB_BASE_REF": "main", "MD2_PR_BASE_SHA": "base",
                 "GITHUB_HEAD_REF": "stutiredboy/squad-md2-qa-fixes", "MD2_PR_HEAD_SHA": "head", "GITHUB_SHA": "merge",
                 "MD2_CALLER_REF": "stutiredboy/Markdown2/.github/workflows/pr-verify.yml@refs/pull/109/merge",
                 "MD2_CALLER_SHA": "merge", "MD2_JOB_REPO": "stutiredboy/Markdown2", "MD2_JOB_SHA": "merge",
                 "MD2_JOB_WORKFLOW": ".github/workflows/verify.yml", "GITHUB_RUN_ID": "1", "GITHUB_RUN_ATTEMPT": "1",
                 "MD2_RUN_GUI_TESTS": "1", "MD2_EXPECT_PANDOC": "1", "GITHUB_WORKSPACE": str(self.directory),
                 "RUNNER_TEMP": str(self.directory), "FIXTURE_ALL": str(self.all), "SWIFT_STATUS": "0", "TEE_STATUS": "0",
                 **overrides},
        )
        executed, launch = [path.read_text().splitlines() if path.exists() else [] for path in files]
        return result, executed, launch


if __name__ == "__main__":
    unittest.main()
