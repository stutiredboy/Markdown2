"""Exercise the packaging CLI with isolated files and mocked platform commands."""

import json
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[2]
LSREGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"


class PackageAppTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="md2-package-test-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        (self.root / "Scripts").mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.log = self.root / "commands.jsonl"
        # Substitute only the fixed OS executable path, not packaging logic.
        source = (REPO / "Scripts/package_app.sh").read_text()
        (self.root / "Scripts/package_app.sh").write_text(
            source.replace(LSREGISTER, str(self.bin / "lsregister"))
        )
        (self.root / "Scripts/SetDefaultMarkdownHandler.swift").write_text(
            (REPO / "Scripts/SetDefaultMarkdownHandler.swift").read_text()
        )
        (self.root / "Resources").mkdir()
        (self.root / "Resources/AppIcon.icns").write_bytes(b"test icon")
        release = self.root / ".build/release"
        release.mkdir(parents=True)
        (release / "Markdown2").write_bytes(b"test executable")
        (release / "MD2_MD2Core.bundle").mkdir()
        (release / "MD2_MD2Core.bundle/test-resource").write_text("resource")
        self.install = self.root / "Installed.app"
        self.install.mkdir()
        (self.install / "original").write_text("keep installed app")
        wrapper = """#!/usr/bin/env python3
import json, os, pathlib, shutil, signal, subprocess, sys
name = pathlib.Path(sys.argv[0]).name
with open(os.environ['MD2_TEST_COMMAND_LOG'], 'a') as log:
    log.write(json.dumps([name] + sys.argv[1:]) + '\\n')
if name == 'ditto':
    if os.environ.get('MD2_TEST_FAIL_COPY') == '1':
        sys.exit(1)
    shutil.copytree(sys.argv[1], sys.argv[2], dirs_exist_ok=True)
if name == 'mv':
    source, destination = map(pathlib.Path, sys.argv[1:])
    if os.environ.get('MD2_TEST_FAIL_PUBLISH') == '1' and source.name == 'New.app':
        sys.exit(1)
    if os.environ.get('MD2_TEST_FAIL_RESTORE') == '1' and source.name == 'Previous.app':
        sys.exit(1)
    subprocess.run(['/bin/mv', source, destination], check=True)
    if destination.name == 'Previous.app' and (interrupt := os.environ.get('MD2_TEST_INTERRUPT')):
        os.kill(os.getppid(), getattr(signal, interrupt))
if name == 'swift' and len(sys.argv) > 1 and pathlib.Path(sys.argv[1]).name == 'SetDefaultMarkdownHandler.swift':
    if os.environ.get('MD2_TEST_FAIL_DEFAULT') == '1':
        print('injected default-handler failure', file=sys.stderr)
        sys.exit(19)
"""
        for tool in ("swift", "codesign", "ditto", "lsregister", "mv"):
            destination = self.bin / tool
            destination.write_text(wrapper)
            destination.chmod(0o755)

    def run_package(
        self, *arguments, ci=False, fail_copy=False, fail_default=False,
        fail_publish=False, fail_restore=False, interrupt=None,
    ):
        env = os.environ.copy()
        for key in ("CI", "GITHUB_REF_NAME", "MARKDOWN2_CODESIGN_IDENTITY"):
            env.pop(key, None)
        env.update(
            PATH=str(self.bin) + os.pathsep + env["PATH"],
            MARKDOWN2_VERSION="v1.2.3",
            MARKDOWN2_INSTALL_APP=str(self.install),
            MD2_TEST_COMMAND_LOG=str(self.log),
        )
        if ci:
            env["CI"] = "true"
        if fail_copy:
            env["MD2_TEST_FAIL_COPY"] = "1"
        if fail_default:
            env["MD2_TEST_FAIL_DEFAULT"] = "1"
        if fail_publish:
            env["MD2_TEST_FAIL_PUBLISH"] = "1"
        if fail_restore:
            env["MD2_TEST_FAIL_RESTORE"] = "1"
        if interrupt:
            env["MD2_TEST_INTERRUPT"] = interrupt.name
        return subprocess.run(
            ["bash", "Scripts/package_app.sh", *arguments], cwd=self.root,
            env=env, text=True, capture_output=True, timeout=30,
        )

    def commands(self):
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def bundle(self):
        with (self.root / "dist/Markdown2.app/Contents/Info.plist").open("rb") as stream:
            return plistlib.load(stream)

    def default_commands(self):
        return [row for row in self.commands() if row[0] == "swift" and row[1] != "build"]

    def assert_document_types(self, bundle, markdown_rank):
        markdown, aliases, plain = bundle["CFBundleDocumentTypes"]
        extensions = ["md", "markdown", "mdown", "mkd"]
        self.assertEqual(markdown["CFBundleTypeExtensions"], extensions)
        self.assertEqual(markdown["LSItemContentTypes"], ["net.daringfireball.markdown", "public.markdown"])
        self.assertEqual(markdown["LSHandlerRank"], markdown_rank)
        self.assertEqual(aliases["CFBundleTypeExtensions"], ["mdown", "mkd"])
        self.assertNotIn("LSItemContentTypes", aliases)
        self.assertEqual(aliases["LSHandlerRank"], "Alternate")
        self.assertEqual(plain["LSItemContentTypes"], ["public.plain-text"])
        self.assertEqual(plain["LSHandlerRank"], "Alternate")
        imported, = bundle["UTImportedTypeDeclarations"]
        self.assertEqual(imported["UTTypeIdentifier"], "net.daringfireball.markdown")
        self.assertEqual(imported["UTTypeTagSpecification"]["public.filename-extension"], extensions)

    def test_default_build_preserves_installation_and_file_associations(self):
        result = self.run_package()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.install / "original").exists())
        self.assertFalse(any(row[0] in ("ditto", "lsregister") for row in self.commands()))
        self.assertEqual(self.default_commands(), [])
        self.assertEqual(self.bundle()["CFBundleIdentifier"], "dev.codex.md2.development")
        self.assertEqual(self.bundle()["LSMinimumSystemVersion"], "26.0")
        self.assert_document_types(self.bundle(), "Alternate")

    def test_release_build_preserves_distributed_identity_and_has_no_install_side_effects(self):
        result = self.run_package("--release", ci=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.bundle()["CFBundleIdentifier"], "dev.codex.md2")
        self.assertEqual(self.bundle()["CFBundleShortVersionString"], "1.2.3")
        self.assertEqual(self.bundle()["LSMinimumSystemVersion"], "26.0")
        self.assert_document_types(self.bundle(), "Owner")
        self.assertTrue((self.install / "original").exists())
        self.assertFalse(any(row[0] in ("ditto", "lsregister") for row in self.commands()))
        self.assertEqual(self.default_commands(), [])

    def test_install_is_explicit_and_does_not_set_default(self):
        result = self.run_package("--install", str(self.install))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.install / "Contents/Info.plist").exists())
        self.assertTrue(any(row[0] == "ditto" for row in self.commands()))
        self.assertEqual(self.default_commands(), [])
        self.assertEqual(list(self.root.glob(".md2-install.*")), [])

    def test_set_default_requires_explicit_install_before_build(self):
        result = self.run_package("--set-default")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.commands(), [])
        self.assertTrue((self.install / "original").exists())

    def test_default_handler_change_requires_both_options(self):
        result = self.run_package("--install", str(self.install), "--set-default")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.default_commands(), [["swift", str((self.root / "Scripts/SetDefaultMarkdownHandler.swift").resolve()), str(self.install.resolve())]])
        self.assertEqual(self.bundle()["CFBundleIdentifier"], "dev.codex.md2.development")

    def test_default_helper_failure_is_not_reported_as_success(self):
        result = self.run_package("--install", str(self.install), "--set-default", fail_default=True)
        self.assertEqual(result.returncode, 19, result.stderr)
        self.assertIn("injected default-handler failure", result.stderr)
        self.assertNotIn("as the default Markdown editor", result.stdout)
        self.assertTrue((self.install / "Contents/Info.plist").exists())

    def test_default_helper_receives_the_exact_installed_path_with_spaces(self):
        target = self.root / "Markdown2 Daily Build.app"
        result = self.run_package("--release", "--install", str(target), "--set-default")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.default_commands()[0][2:], [str(target.resolve())])

    def test_ci_rejects_installation_before_build(self):
        result = self.run_package("--install", str(self.install), ci=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.commands(), [])
        self.assertTrue((self.install / "original").exists())

    def test_invalid_options_and_destinations_fail_before_build(self):
        for arguments in (("--unknown",), ("--install",),
                          ("--install", "/"), ("--install", "relative.app"),
                          ("--install", str(self.root / "dist/Markdown2.app"))):
            with self.subTest(arguments=arguments):
                result = self.run_package(*arguments)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(self.commands(), [])
                self.assertTrue((self.install / "original").exists())

    def test_help_is_read_only(self):
        result = self.run_package("--help")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--install", result.stdout)
        self.assertEqual(self.commands(), [])

    def test_failed_install_copy_preserves_existing_app(self):
        result = self.run_package("--install", str(self.install), fail_copy=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue((self.install / "original").exists())
        self.assertFalse(any(row[0] == "lsregister" for row in self.commands()))
        self.assertEqual(list(self.root.glob(".md2-install.*")), [])

    def test_failed_install_publish_restores_existing_app_and_cleans_staging(self):
        result = self.run_package("--install", str(self.install), fail_publish=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue((self.install / "original").exists())
        self.assertFalse(any(row[0] == "lsregister" for row in self.commands()))
        self.assertEqual(list(self.root.glob(".md2-install.*")), [])

    def test_failed_restore_preserves_the_backup_and_reports_its_path(self):
        result = self.run_package("--install", str(self.install), fail_publish=True, fail_restore=True)
        self.assertNotEqual(result.returncode, 0)
        stages = list(self.root.glob(".md2-install.*"))
        self.assertEqual(len(stages), 1)
        previous = stages[0] / "Previous.app"
        self.assertTrue((previous / "original").exists())
        self.assertIn(str(previous.resolve()), result.stderr)

    def test_install_signals_restore_existing_app_and_clean_staging(self):
        for interrupt in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
            with self.subTest(interrupt=interrupt):
                result = self.run_package("--install", str(self.install), interrupt=interrupt)
                self.assertEqual(result.returncode, 128 + interrupt, result.stderr)
                self.assertTrue((self.install / "original").exists())
                self.assertEqual(list(self.root.glob(".md2-install.*")), [])
        self.assertFalse(any(row[0] == "lsregister" for row in self.commands()))

    def test_install_refuses_symlink_destination(self):
        alias = self.root / "Alias.app"
        alias.symlink_to(self.install, target_is_directory=True)
        result = self.run_package("--install", str(alias))
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue((self.install / "original").exists())
        self.assertEqual(self.commands(), [])

    def test_build_refuses_redirected_output_directory(self):
        external = self.root / "external"
        external.mkdir()
        app = external / "Markdown2.app"
        app.mkdir()
        marker = app / "original"
        marker.write_text("keep external app")
        (self.root / "dist").symlink_to(external, target_is_directory=True)
        for arguments in ((), ("--release",)):
            with self.subTest(arguments=arguments):
                result = self.run_package(*arguments)
                self.assertNotEqual(result.returncode, 0)
                self.assertTrue(marker.exists())
                self.assertEqual(self.commands(), [])

    def test_build_refuses_dangling_output_directory_link(self):
        missing = self.root / "missing-external"
        (self.root / "dist").symlink_to(missing, target_is_directory=True)
        result = self.run_package()
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(missing.exists())
        self.assertEqual(self.commands(), [])


if __name__ == "__main__":
    unittest.main()
