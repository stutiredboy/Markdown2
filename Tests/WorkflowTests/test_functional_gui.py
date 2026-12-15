from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class FunctionalGUIPipeline(unittest.TestCase):
    def test_preserves_pipeline_exit_precedence_and_runs_diagnostics(self):
        for runner, tee_code, checker, bundle, expected in [
            (0, 0, 0, 0, 0), (42, 0, 1, 0, 42), (0, 43, 0, 0, 43),
            (0, 0, 44, 0, 44), (42, 43, 44, 0, 42), (0, 0, 0, 45, 45),
        ]:
            with self.subTest(runner=runner, tee=tee_code, checker=checker, bundle=bundle), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                scripts = root / "Scripts"
                scripts.mkdir()
                binaries = root / "bin"
                binaries.mkdir()
                shutil.copyfile(ROOT / "Scripts/functional_test.sh", scripts / "functional_test.sh")
                (scripts / "package_app.sh").write_text(
                    '#!/bin/bash\nmkdir -p dist/Markdown2.app/Contents/{MacOS,Resources/MD2_MD2Core.bundle}\n'
                    'touch dist/Markdown2.app/Contents/{Info.plist,MacOS/Markdown2,Resources/AppIcon.icns}\n'
                    'chmod +x dist/Markdown2.app/Contents/MacOS/Markdown2\n')
                commands = {
                    "swift": '''
if [ "$2" = list ]; then echo MD2CoreTests.Example/testOne; exit 0; fi
if [ "$MD2_RUN_GUI_TESTS" = 1 ]; then
  echo runner-output
  echo runner-diagnostic >&2
  exit "$RUNNER_CODE"
fi''',
                    "python3": '''
if [ "$1" = Scripts/check_test_skips.py ]; then
  echo "check: $*"
  exit "$CHECKER_CODE"
fi
if [ "$1" = Scripts/verify_macos_bundle.py ]; then
  echo "bundle: $*"
  exit "$BUNDLE_CODE"
fi
if [ "$1" = - ]; then cat >/dev/null; fi''',
                    "tee": '/usr/bin/tee "$@"\nexit "$TEE_CODE"',
                    "plutil": "exit 0",
                    "codesign": "exit 0",
                }
                for name, text in commands.items():
                    path = binaries / name
                    path.write_text("#!/bin/bash\n" + text + "\n")
                    path.chmod(0o755)
                env = dict(os.environ, PATH=f"{binaries}:{os.environ['PATH']}", TMPDIR=str(root),
                           HOME=str(root), CFFIXED_USER_HOME=str(root), RUNNER_CODE=str(runner),
                           TEE_CODE=str(tee_code), CHECKER_CODE=str(checker), BUNDLE_CODE=str(bundle))
                env.pop("MD2_RUN_GUI_TESTS", None)
                result = subprocess.run(["/bin/bash", str(scripts / "functional_test.sh"), "--gui"],
                                        env=env, capture_output=True, text=True, check=False)
                self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
                self.assertIn("GUI results:", result.stdout)
                self.assertIn("runner-diagnostic", result.stdout)
                self.assertIn("check: Scripts/check_test_skips.py", result.stdout)
                self.assertEqual("bundle: Scripts/verify_macos_bundle.py --app dist/Markdown2.app" in result.stdout,
                                 runner == tee_code == checker == 0)
                self.assertEqual("Local verification passed." in result.stdout, expected == 0)
