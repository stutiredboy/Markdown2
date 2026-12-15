"""Check the fixed platform and the fail-closed packaging gates."""

import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import unittest

from test_test_lanes import read_steps


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Scripts"))
from verify_macos_bundle import verify_app, verify_load_commands


JOB_RUNNERS = {
    "pr-verify": {"verify": None, "verify-outputs": "ubuntu-latest"},
    "verify": {"build-test-package": "macos-26", "gui-tests": "macos-26", "artifact-handoff": "ubuntu-latest"},
    "release": {"verify": None, "release": "macos-26"},
}
TAG_CONDITION = "github.event_name == 'push' && startsWith(github.ref, 'refs/tags/v')"
APP = "dist/Markdown2.app"
IMAGE_APP = "$mount_dir/Markdown2.app"
CHECK_APP = ["python3", "Scripts/verify_macos_bundle.py", "--app", APP]
CHECK_MOUNT = ["python3", "Scripts/verify_macos_bundle.py", "--app", IMAGE_APP]
COMPARE_MOUNT = [
    ["cmp", f"{APP}/{entry}", f"{IMAGE_APP}/{entry}"]
    for entry in ("Contents/Info.plist", "Contents/MacOS/Markdown2")
]


def require(condition, reason):
    if not condition:
        raise AssertionError(reason)


def jobs_in(workflow):
    blocks = re.split(r"(?m)^  ([\w-]+):[ \t]*\n", workflow.split("\njobs:\n", 1)[1])
    return dict(zip(blocks[1::2], blocks[2::2]))


def fields(block, label, indent):
    prefix = " " * indent
    return re.findall(rf"(?m)^{prefix}{label}[ \t]*:[ \t]*(.*)$", block)


def validate_workflow(name, workflow):
    jobs = jobs_in(workflow)
    require(jobs.keys() == JOB_RUNNERS[name].keys(), f"{name}: job IDs changed")
    triggers = workflow.split("\non:\n", 1)[1].split("\npermissions:\n", 1)[0]
    expected_events = {"pr-verify": ["pull_request"], "verify": ["workflow_call"],
                       "release": ["workflow_dispatch", "push"]}
    require(re.findall(r"(?m)^  ([\w-]+):[ \t]*$", triggers) == expected_events[name],
            f"{name}: unexpected trigger")
    if name == "pr-verify":
        require(triggers.split() == ["pull_request:", "branches:", "-", "main"],
                "PR trigger must target main")
    if name == "release":
        require(triggers.split("  push:\n", 1)[1].split() == ["tags:", "-", '"v*"']
                and "        default: v0.0.0\n" in triggers,
                "release must verify on manual runs and publish only v tags")

    permissions = re.findall(r"(?m)^( *)permissions:[ \t]*\n +contents: (read|write)$", workflow)
    expected_permissions = [("", "read")] + ([("    ", "write")] if name == "release" else [])
    require(permissions == expected_permissions
            and len(re.findall(r"(?m)^ *permissions[ \t]*:", workflow)) == len(expected_permissions)
            and re.findall(r"(?m)^ +[\w-]+: (?:read|write|none)$", workflow)
            == (["  contents: read", "      contents: write"] if name == "release" else ["  contents: read"]),
            f"{name}: unexpected workflow permissions")
    for job, runner in JOB_RUNNERS[name].items():
        block = jobs[job]
        require(fields(block, "runs-on", 4) == ([runner] if runner else []), f"{job}: missing or wrong runner")
        guard = ["${{ " + TAG_CONDITION + " }}"] if job == "release" else []
        require(fields(block, "if", 4) == guard and not fields(block, "continue-on-error", 4),
                f"{job}: unexpected conditional or tolerated failure")
        if job == "verify":
            require(fields(block, "uses", 4) == ["./.github/workflows/verify.yml"], "reusable workflow changed")
            continue
        require("          ref: ${{ github.sha }}\n" in block, f"{job}: wrong checkout")
        if job in ("verify-outputs", "release", "artifact-handoff"):
            producer = "build-test-package" if job == "artifact-handoff" else "verify"
            dependencies = "[build-test-package, gui-tests]" if job == "artifact-handoff" else producer
            require(fields(block, "needs", 4) == [dependencies], f"{job}: artifact dependencies changed")
            outputs = f"needs.{producer}.outputs."
            require(fields(block, "artifact-ids", 10) == [f"${{{{ {outputs}artifact-id }}}}"]
                    and fields(block, "EXPECTED_DMG_SHA256", 10) == [f"${{{{ {outputs}dmg-sha256 }}}}"],
                    f"{job}: artifact output identity changed")
    if name == "verify":
        steps = read_steps(workflow)
        gates = [(index, step) for index, step in enumerate(steps) if any(
            command[:2] == CHECK_APP[:2] for command in step.commands)]
        require(len(gates) == 2, "expected independent standalone and mounted app checks")
        (_, standalone), (_, mounted) = gates
        require(standalone.keys == {"name", "env", "run"}
                and standalone.commands[:2] == [["set", "-euo", "pipefail"], CHECK_APP],
                "standalone app check must propagate failure")
        mount_command = ["hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen",
                         "-mountpoint", "$mount_dir", "dist/Markdown2.dmg"]
        require(mounted.keys == {"name", "run"}
                and mounted.commands[0] == ["set", "-euo", "pipefail"]
                and mounted.commands[-5:] == [
                    mount_command, CHECK_MOUNT, ["codesign", "--verify", "--deep", "--strict", IMAGE_APP],
                    *COMPARE_MOUNT,
                ], "mounted app check and exact byte comparisons must follow read-only attach")
        require(gates[-1][0] < next(index for index, step in enumerate(steps) if "id: package-digest" in step.raw),
                "bundle checks must precede artifact integrity handoff")
        require("value: ${{ jobs.build-test-package.outputs.artifact-id }}" in workflow
                and "value: ${{ jobs.build-test-package.outputs.dmg-sha256 }}" in workflow
                and "artifact-id: ${{ steps.upload-package.outputs.artifact-id }}" in workflow
                and "dmg-sha256: ${{ steps.package-digest.outputs.sha256 }}" in workflow,
                "shared workflow must return the verified ID and digest")


class PlatformWorkflows(unittest.TestCase):
    def test_manifest_and_all_five_job_runners(self):
        manifest = (ROOT / "Package.swift").read_text()
        self.assertEqual(manifest.splitlines()[0], "// swift-tools-version: 6.0")
        self.assertEqual(re.findall(r"\.macOS\(([^)]+)\)", manifest), ['"26.0"'])
        self.assertIn("python3 Scripts/verify_macos_bundle.py --app dist/Markdown2.app\n",
                      (ROOT / "Scripts/functional_test.sh").read_text().split("bash Scripts/package_app.sh\n", 1)[1])
        for name in JOB_RUNNERS:
            with self.subTest(workflow=name):
                validate_workflow(name, self.read_workflow(name))

    def test_missing_wrong_and_conditional_jobs_are_rejected_by_block(self):
        for name, runners in JOB_RUNNERS.items():
            source = self.read_workflow(name)
            for job, runner in runners.items():
                if runner is None:
                    continue
                block = jobs_in(source)[job]
                for alternative in ("", "macos-15", "macos-latest", "macos-26" if runner == "ubuntu-latest" else "ubuntu-latest"):
                    changed = block.replace(f"    runs-on: {runner}\n", f"    runs-on: {alternative}\n" if alternative else "")
                    with self.subTest(job=job, alternative=alternative), self.assertRaises(AssertionError):
                        validate_workflow(name, source.replace(f"  {job}:\n{block}", f"  {job}:\n{changed}", 1))
                with self.subTest(job=job), self.assertRaises(AssertionError):
                    validate_workflow(name, source.replace(f"  {job}:\n", f"  {job}:\n    if: false\n", 1))

    def test_bypassed_permissions_tag_and_handoff_are_rejected(self):
        for name, before, after in [
            ("pr-verify", "  contents: read", "  contents: write"),
            ("pr-verify", "  contents: read", "  contents: read\n  issues: write"),
            ("pr-verify", "      - main\n", "      - main\n      - staging\n"),
            ("pr-verify", "artifact-ids: ${{ needs.verify.outputs.artifact-id }}", "artifact-ids: 1"),
            ("release", TAG_CONDITION, "true"),
            ("release", '      - "v*"\n', '      - "v*"\n      - "*"\n'),
            ("verify", "needs: [build-test-package, gui-tests]", "needs: build-test-package"),
            ("verify", '          python3 Scripts/verify_macos_bundle.py --app "$mount_dir/Markdown2.app"\n', ""),
            ("verify", '          cmp dist/Markdown2.app/Contents/Info.plist', '          true # cmp dist/Markdown2.app/Contents/Info.plist'),
        ]:
            with self.subTest(workflow=name, changed=before):
                workflow = self.read_workflow(name)
                self.assertIn(before, workflow)
                with self.assertRaises(AssertionError):
                    validate_workflow(name, workflow.replace(before, after, 1))

    @staticmethod
    def read_workflow(name):
        return (ROOT / ".github" / "workflows" / f"{name}.yml").read_text()


def load_commands(binary, platform="1", floor="26.0"):
    return (f"{binary}:\nLoad command 0\n      cmd LC_BUILD_VERSION\n"
            f"  cmdsize 32\n platform {platform}\n    minos {floor}\n      sdk 27.2\n"
            "   ntools 1\n     tool 3\n  version 27106.0\n")


class PackagePlatform(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.app = Path(directory.name) / "Markdown2 proposed.app"
        self.binary = self.app / "Contents/MacOS/Markdown2"
        self.binary.parent.mkdir(parents=True)
        self.binary.touch(mode=0o700)
        self.write_plist(LSMinimumSystemVersion="26.0")

    def write_plist(self, **fields):
        with (self.app / "Contents/Info.plist").open("wb") as stream:
            plistlib.dump({"CFBundleExecutable": "Markdown2", **fields}, stream)

    def test_app_checks_plist_and_macho_against_independent_floor(self):
        def simulated_tools(floor):
            def run(command):
                self.assertEqual(command[-1], str(self.binary.resolve()))
                return "arm64\n" if command[1] == "lipo" else load_commands(command[-1], floor=floor)
            return run

        verify_app(self.app, simulated_tools("26.0"))
        for fields, floor in [
            ({"LSMinimumSystemVersion": "15.0"}, "26.0"),
            ({"LSMinimumSystemVersion": "26.0"}, "15.0"),
            ({"LSMinimumSystemVersion": "15.0"}, "15.0"),
            ({"LSMinimumSystemVersion": "26.1"}, "26.1"),
            ({"LSMinimumSystemVersion": "26.0"}, "26.1"),
            ({"LSMinimumSystemVersion": 26}, "26.0"),
            ({"LSMinimumSystemVersion": "26.0", "CFBundleExecutable": "Other"}, "26.0"),
            ({}, "26.0"),
        ]:
            with self.subTest(fields=fields, floor=floor), self.assertRaises(ValueError):
                self.write_plist(**fields)
                verify_app(self.app, simulated_tools(floor))
        self.write_plist(LSMinimumSystemVersion="26.0")
        self.binary.chmod(0o600)
        with self.assertRaises(ValueError):
            verify_app(self.app, simulated_tools("26.0"))
        misplaced = self.app.parent / "unpackaged-binary"
        self.binary.rename(misplaced)
        misplaced.chmod(0o700)
        self.binary.symlink_to(misplaced)
        with self.assertRaises(ValueError):
            verify_app(self.app, simulated_tools("26.0"))

    def test_load_command_rejects_wrong_platform_missing_floor_duplicate_and_extra_slice(self):
        binary = self.binary
        valid = load_commands(binary)
        verify_load_commands(binary, "arm64", valid)
        verify_load_commands(binary, "arm64", valid + "Load command 1\n      cmd LC_SEGMENT_64\nSection\n"
                             "Load command 2\n      cmd LC_LOAD_DYLIB\ncompatibility version 1.0.0\n")
        verify_load_commands(binary, "arm64", load_commands(binary, platform="MACOS"))
        for architectures, commands in [
            ("arm64 x86_64", valid), ("arm64e", valid), ("", valid),
            ("arm64", load_commands(binary, platform="2")),
            ("arm64", load_commands(binary, floor="15.0").replace("sdk 27.2", "sdk 26.0")),
            ("arm64", valid.replace("    minos 26.0\n", "")),
            ("arm64", valid.replace("LC_BUILD_VERSION", "LC_VERSION_MIN_MACOSX")),
            ("arm64", valid.replace("cmdsize 32", "cmdsize 24")),
            ("arm64", valid + valid.split("\n", 1)[1].replace("Load command 0", "Load command 1")),
            ("arm64", valid + valid.replace("Load command 0", "Load command 1")),
        ]:
            with self.subTest(architectures=architectures, commands=commands), self.assertRaises(ValueError):
                verify_load_commands(binary, architectures, commands)

    def test_cli_propagates_failed_platform_tool(self):
        bin_dir = self.app.parent / "tools"
        bin_dir.mkdir()
        tool = bin_dir / "xcrun"
        tool.write_text("#!/bin/sh\nif [ \"$1\" = lipo ]; then echo arm64; else exit 6; fi\n")
        tool.chmod(0o700)
        result = subprocess.run(
            [sys.executable, str(ROOT / "Scripts/verify_macos_bundle.py"), "--app", str(self.app)],
            env=dict(os.environ, PATH=f"{bin_dir}{os.pathsep}{os.environ['PATH']}"),
            capture_output=True, text=True, check=False,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("non-zero exit status 6", result.stderr)

    def test_the_workflow_comparisons_reject_either_mounted_file_changed(self):
        workflow = PlatformWorkflows.read_workflow("verify")
        mounts = next(step for step in read_steps(workflow) if CHECK_MOUNT in step.commands)
        release = self.app.parent / APP
        mounted = self.app.parent / "mount/Markdown2.app"
        for app in (release, mounted):
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Info.plist").write_bytes(b"plist")
            (app / "Contents/MacOS/Markdown2").write_bytes(b"mach-o")
        commands = [command for command in mounts.commands if command[0] == "cmp"]
        self.assertEqual(commands, COMPARE_MOUNT)

        def compare():
            return [
                subprocess.run([command[0], command[1], command[2].replace("$mount_dir", "mount")],
                               cwd=self.app.parent, capture_output=True, check=False).returncode
                for command in commands
            ]

        self.assertEqual(compare(), [0, 0])
        for index, entry in enumerate(("Contents/Info.plist", "Contents/MacOS/Markdown2")):
            with self.subTest(entry=entry):
                (mounted / entry).write_bytes(b"changed")
                self.assertEqual(compare(), [1, 0] if index == 0 else [0, 1])
                (mounted / entry).write_bytes((release / entry).read_bytes())
