"""Guard the explicit Swift test lanes in the current shared-workflow format.

This deliberately reads only build-test-package's existing indentation and
literal run blocks. It is not a general YAML or shell parser; changing that
format requires reviewing the guard rather than silently losing a gate.
"""

from dataclasses import dataclass
from pathlib import Path
import re
import shlex
import unittest


WORKFLOW = Path(__file__).resolve().parents[2] / ".github/workflows/verify.yml"
LOCAL_SCRIPT = WORKFLOW.parents[2] / "Scripts/functional_test.sh"
RENDER = "P1RegressionTests.renderingYieldsMainActorAndLatestRevisionWins"
EXPORT = "SelfContainedHTMLExportTests.exportImageBuilderRunsOffMainActorWhileInputCanContinue"
SCALING = "InlineRenderingPerformanceTests"
BLOCK = "BlockRenderingPerformanceTests"
REPLACEMENT = "LiteralReplacementPerformanceTests"
WATCHER = "DispatchSourceFileWatcherTests"
PASTE_ACCOUNTING = "MarkdownPasteResidualRegressionTests.largePrefixWithManyNodesUsesIncrementalOutputAccounting"
RELATIVE_LINKS = "WebDocumentLoaderTests.thousandsOfRelativeLinksRewriteWithoutQuadraticGrowth"
PASTE_BOUNDARY = "MarkdownPasteResidualRegressionTests.finalHTMLBytesAreInclusiveAfterOuterWhitespaceRemoval"
AUTOSAVE = "DocumentAutosaveTests"


def default_command():
    command = ["swift", "test"]
    for test in (RENDER, SCALING, EXPORT, BLOCK, REPLACEMENT, WATCHER, PASTE_ACCOUNTING, RELATIVE_LINKS, PASTE_BOUNDARY, AUTOSAVE):
        command.extend(["--skip", test])
    return command


@dataclass
class Step:
    raw: str
    keys: set[str]
    commands: list[list[str]]


def read_steps(workflow):
    match = re.search(
        r"^  build-test-package:\n(.*?)(?=^  [\w-]+:|\Z)",
        workflow, re.MULTILINE | re.DOTALL,
    )
    if not match or "    steps:\n" not in match[1]:
        raise AssertionError("Expected literal build-test-package steps")
    header, body = match[1].split("    steps:\n", 1)
    if re.search(r"^    (if|continue-on-error)\s*:", header, re.MULTILINE):
        raise AssertionError("Test job must not be conditional or tolerate failure")
    starts = list(re.finditer(r"^      - ", body, re.MULTILINE))
    steps = []
    for index, start in enumerate(starts):
        end = starts[index + 1].start() if index + 1 < len(starts) else len(body)
        raw = body[start.start():end]
        keys = set(re.findall(r"^(?:      - |        )([\w-]+)\s*:", raw, re.MULTILINE))
        run = re.search(r"^        run: (.*)$", raw, re.MULTILINE)
        commands = []
        if run:
            if run[1] == "|":
                lines = []
                for line in raw[run.end():].splitlines():
                    if line.strip() and not line.startswith("          "):
                        break
                    lines.append(line.strip())
            else:
                lines = [run[1]]
            commands = [tokens for line in lines if (tokens := shlex.split(line, comments=True))]
        steps.append(Step(raw, keys, commands))
    return steps


def validate_lanes(workflow):
    steps = read_steps(workflow)

    def unique_step(predicate, label):
        found = [(index, step) for index, step in enumerate(steps) if predicate(step)]
        if len(found) != 1:
            raise AssertionError(f"Expected exactly one {label} step")
        return found[0]

    package_index, _ = unique_step(
        lambda step: ["bash", "Scripts/package_app.sh", "--release"] in step.commands,
        "package",
    )
    default_index, default = unique_step(
        lambda step: any(command[:2] == ["swift", "test"] and "--skip" in command
                         for command in step.commands),
        "default test",
    )
    if default.commands != [default_command()]:
        raise AssertionError("Default exclusions must exactly match the isolated gates")

    gates = [(default_index, default)]
    isolated = {}
    for test in (RENDER, SCALING, EXPORT, BLOCK, REPLACEMENT, WATCHER, PASTE_ACCOUNTING, RELATIVE_LINKS, PASTE_BOUNDARY, AUTOSAVE):
        isolated[test] = unique_step(
            lambda step: ["swift", "test", "--filter", test] in step.commands,
            f"isolated {test}",
        )
        gates.append(isolated[test])
    if isolated[RENDER][0] != isolated[EXPORT][0]:
        raise AssertionError("Both heartbeat commands belong to the same mandatory step")
    if isolated[RENDER][1].commands != [
        ["set", "-euo", "pipefail"],
        ["swift", "test", "--filter", RENDER],
        ["swift", "test", "--filter", EXPORT],
    ]:
        raise AssertionError("Heartbeats must run sequentially with failure propagation")
    if isolated[SCALING][1].commands != [["swift", "test", "--filter", SCALING]]:
        raise AssertionError("Inline scaling must run its exact isolated filter")
    for test in (WATCHER, PASTE_ACCOUNTING, RELATIVE_LINKS, PASTE_BOUNDARY, AUTOSAVE):
        if isolated[test][1].commands != [["swift", "test", "--filter", test]]:
            raise AssertionError(f"{test} must run its exact isolated filter")
    if isolated[RELATIVE_LINKS][0] != isolated[PASTE_ACCOUNTING][0] + 1:
        raise AssertionError("Relative link rewriting must run immediately after large HTML paste accounting")
    if isolated[BLOCK][0] != isolated[REPLACEMENT][0] or isolated[BLOCK][1].commands != [
        ["set", "-euo", "pipefail"],
        ["swift", "test", "--filter", BLOCK],
        ["swift", "test", "--filter", REPLACEMENT],
    ]:
        raise AssertionError("Block and replacement scaling must run sequentially with failure propagation")
    for earlier, later in ((RELATIVE_LINKS, PASTE_BOUNDARY), (PASTE_BOUNDARY, AUTOSAVE)):
        if isolated[later][0] != isolated[earlier][0] + 1:
            raise AssertionError(f"{later} must run immediately after {earlier}")
    for index, step in gates:
        if index >= package_index:
            raise AssertionError("Every test gate must precede packaging")
        if step.keys != {"name", "run"}:
            raise AssertionError("Test gates must be unconditional literal run steps")


def validate_local_lanes(script):
    """Check this script's literal top-level calls, not arbitrary shell syntax."""
    commands = []
    package = []
    settings = []
    nesting = []
    for index, line in enumerate(script.splitlines()):
        tokens = shlex.split(line, comments=True)
        if not tokens:
            continue
        first = tokens[0]
        if first == "set":
            settings.append((index, tokens))
        if tokens[:2] == ["swift", "test"]:
            if nesting or line != line.lstrip():
                raise AssertionError("Local test gates must be unconditional top-level calls")
            commands.append((index, tokens))
        if tokens[:2] == ["bash", "Scripts/package_app.sh"]:
            if nesting:
                raise AssertionError("Local packaging must follow the top-level test gates")
            package.append(index)
        # The current CLI uses a case block and a single-line argument check;
        # GUI work uses a later if block. Reject wrappers around mandatory gates.
        if first == "case":
            nesting.append("esac")
        elif first == "if" and not re.search(r";\s*fi\s*$", line):
            nesting.append("fi")
        elif first in {"for", "while", "until", "select"}:
            nesting.append("done")
        elif re.search(r"\(\)\s*\{\s*$", line) or first == "{":
            nesting.append("}")
        elif first == "(":
            nesting.append(")")
        elif first in {"esac", "fi", "done", "}"} or (
            first == ")" and line.lstrip().startswith(")")
        ):
            if not nesting or nesting.pop() != first:
                raise AssertionError("Unexpected local script control layout")
    expected = [default_command()] + [
        ["swift", "test", "--filter", test]
        for test in (SCALING, BLOCK, REPLACEMENT, RENDER, EXPORT, WATCHER, PASTE_ACCOUNTING, RELATIVE_LINKS, PASTE_BOUNDARY, AUTOSAVE)
    ]
    if [tokens for _, tokens in commands] != expected:
        raise AssertionError("Local exclusions must have exact executable isolated gates")
    if len(package) != 1 or any(index >= package[0] for index, _ in commands):
        raise AssertionError("All local test gates must precede packaging")
    before_package = [(index, tokens) for index, tokens in settings if index < package[0]]
    if len(before_package) != 1 or before_package[0][1] != ["set", "-euo", "pipefail"]:
        raise AssertionError("Local gates must preserve shell failure propagation")
    if before_package[0][0] >= commands[0][0]:
        raise AssertionError("Shell failure propagation must precede all test gates")


class TestLaneTests(unittest.TestCase):
    def setUp(self):
        self.workflow = WORKFLOW.read_text()
        self.heartbeat = next(step for step in read_steps(self.workflow)
                              if ["swift", "test", "--filter", EXPORT] in step.commands)
        self.block = next(step for step in read_steps(self.workflow)
                          if ["swift", "test", "--filter", BLOCK] in step.commands)
        self.local = LOCAL_SCRIPT.read_text()

    def reject(self, workflow):
        with self.assertRaises(AssertionError):
            validate_lanes(workflow)

    def test_real_workflow_preserves_all_mandatory_test_lanes(self):
        validate_lanes(self.workflow)

    def test_real_local_script_preserves_the_same_mandatory_lanes(self):
        validate_local_lanes(self.local)

    def test_block_gate_or_exclusion_cannot_be_omitted(self):
        self.reject(self.workflow.replace(self.block.raw, "", 1))
        self.reject(self.workflow.replace(f" --skip '{BLOCK}'", "", 1))

    def test_replacement_gate_or_exclusion_cannot_be_omitted(self):
        command = f"swift test --filter '{REPLACEMENT}'\n"
        self.reject(self.workflow.replace(f"          {command}", "", 1))
        self.reject(self.workflow.replace(f" --skip '{REPLACEMENT}'", "", 1))
        with self.assertRaises(AssertionError):
            validate_local_lanes(self.local.replace(command, "", 1))

    def test_single_command_gate_or_exclusion_cannot_be_omitted(self):
        for test in (WATCHER, PASTE_ACCOUNTING, RELATIVE_LINKS, PASTE_BOUNDARY, AUTOSAVE):
            with self.subTest(test=test):
                self.reject(self.workflow.replace(f" --skip '{test}'", "", 1))
                self.reject(self.workflow.replace(f"        run: swift test --filter '{test}'\n", "", 1))
                with self.assertRaises(AssertionError):
                    validate_local_lanes(self.local.replace(f"swift test --filter '{test}'\n", "", 1))
        for test in (PASTE_BOUNDARY, AUTOSAVE):
            command = f"swift test --filter '{test}'"
            step = next(step for step in read_steps(self.workflow) if ["swift", "test", "--filter", test] in step.commands)
            package = next(step for step in read_steps(self.workflow) if ["bash", "Scripts/package_app.sh", "--release"] in step.commands)
            for suffix in (" || true", " &"):
                self.reject(self.workflow.replace(f"run: {command}\n", f"run: {command}{suffix}\n", 1))
                with self.assertRaises(AssertionError):
                    validate_local_lanes(self.local.replace(f"{command}\n", f"{command}{suffix}\n", 1))
            for prefix in ("        if: false\n", "        continue-on-error: true\n", "        # "):
                self.reject(self.workflow.replace(f"        run: {command}\n", f"{prefix}        run: {command}\n", 1))
            reordered = self.workflow.replace(step.raw, "", 1).replace(package.raw, package.raw + step.raw, 1)
            self.reject(reordered)

    def test_block_gate_cannot_be_conditional_or_tolerate_failure(self):
        for field in ("continue-on-error: true", "if: false", "if : false"):
            with self.subTest(field=field):
                changed = self.block.raw.replace("        run:", f"        {field}\n        run:", 1)
                self.reject(self.workflow.replace(self.block.raw, changed, 1))
        for suffix in (" || true", " ; true", " &"):
            with self.subTest(suffix=suffix):
                self.reject(self.workflow.replace(f"--filter '{BLOCK}'", f"--filter '{BLOCK}'{suffix}", 1))

    def test_block_gate_after_packaging_is_rejected(self):
        package = next(step for step in read_steps(self.workflow)
                       if ["bash", "Scripts/package_app.sh", "--release"] in step.commands)
        changed = self.workflow.replace(self.block.raw, "", 1)
        self.reject(changed.replace(package.raw, package.raw + self.block.raw, 1))

    def test_local_lane_bypasses_are_rejected(self):
        command = f"swift test --filter '{BLOCK}'\n"
        mutations = [
            self.local.replace(command, "", 1),
            self.local.replace(f" --skip '{BLOCK}'", "", 1),
            self.local.replace(command, f"# {command}", 1),
            self.local.replace(command, "if false; then\n" + command + "fi\n", 1),
            self.local.replace(command, command.rstrip() + " || true\n", 1),
            self.local.replace(command, command.rstrip() + " &\n", 1),
            self.local.replace("set -euo pipefail\n", "", 1),
            self.local.replace(command, "set +e\n" + command, 1),
            self.local.replace(command, "", 1).replace(
                "bash Scripts/package_app.sh\n", "bash Scripts/package_app.sh\n" + command, 1),
        ]
        for index, changed in enumerate(mutations):
            with self.subTest(mutation=index), self.assertRaises(AssertionError):
                validate_local_lanes(changed)

    def test_local_subshell_cannot_swallow_a_failed_gate(self):
        command = f"swift test --filter '{BLOCK}'\n"
        changed = self.local.replace(command, "(\n" + command + ") || true\n", 1)
        with self.assertRaises(AssertionError):
            validate_local_lanes(changed)

    def test_exclusion_without_executable_isolated_filter_is_rejected(self):
        command = f"          swift test --filter '{EXPORT}'\n"
        # Its name remains in the default skip and even this comment; neither
        # occurrence can substitute for a command in the actual run block.
        self.reject(self.workflow.replace(command, f"          # {command.strip()}\n", 1))

    def test_unpaired_default_exclusion_is_rejected(self):
        self.reject(self.workflow.replace(f" --skip '{EXPORT}'", "", 1))

    def test_gate_failure_or_condition_bypasses_are_rejected(self):
        for field in ("continue-on-error: true", "if: false", "if : false"):
            with self.subTest(field=field):
                changed = self.heartbeat.raw.replace("        run: |", f"        {field}\n        run: |", 1)
                self.reject(self.workflow.replace(self.heartbeat.raw, changed, 1))
        self.reject(self.workflow.replace("  build-test-package:\n", "  build-test-package:\n    if: false\n", 1))

    def test_heartbeat_after_packaging_is_rejected(self):
        package = next(step for step in read_steps(self.workflow)
                       if ["bash", "Scripts/package_app.sh", "--release"] in step.commands)
        changed = self.workflow.replace(self.heartbeat.raw, "", 1)
        self.reject(changed.replace(package.raw, package.raw + self.heartbeat.raw, 1))

    def test_heartbeat_shell_cannot_swallow_a_failed_command(self):
        for old, new in (
            ("          set -euo pipefail\n", ""),
            (f"--filter '{EXPORT}'", f"--filter '{EXPORT}' || true"),
        ):
            with self.subTest(new=new):
                changed = self.heartbeat.raw.replace(old, new, 1)
                self.reject(self.workflow.replace(self.heartbeat.raw, changed, 1))


if __name__ == "__main__":
    unittest.main()
