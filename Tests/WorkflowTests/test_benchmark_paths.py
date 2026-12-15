from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


def require_macos_target(arguments):
    targets = [index for index, argument in enumerate(arguments) if argument == "-target"]
    if len(targets) != 1 or arguments[targets[0] + 1:targets[0] + 2] != ["arm64-apple-macosx26.0"]:
        raise AssertionError("expected exactly one arm64-apple-macosx26.0 target")


class BenchmarkPaths(unittest.TestCase):
    def test_both_scripts_resolve_only_swiftpm_output_and_use_alternate_sources(self):
        for script in ["benchmark_inline.sh", "benchmark_blocks.sh"]:
            for location in ["new", "old", "both", "empty", "error", "missing"]:
                with self.subTest(script=script, location=location), tempfile.TemporaryDirectory() as temporary:
                    sandbox = Path(temporary)
                    checkout = sandbox / r'repo "quote" \ and spaces'
                    scripts = checkout / "Scripts"
                    scripts.mkdir(parents=True)
                    alternate = sandbox / "source only"
                    sources = alternate / "Sources/MD2Core"
                    sources.mkdir(parents=True)
                    (sources / "Core.swift").touch()
                    binaries = sandbox / "tools"
                    binaries.mkdir()
                    output = sandbox / "output"
                    old = checkout / ".build/arm64-apple-macosx/debug"
                    new = checkout / ".build/out/Products/Debug"
                    if location in {"old", "both"}:
                        (old / "MD2_MD2Core.bundle").mkdir(parents=True)
                    if location in {"new", "both"}:
                        (new / "MD2_MD2Core.bundle").mkdir(parents=True)
                    for name in [script, "benchmark_bundle.sh"]:
                        shutil.copyfile(ROOT / "Scripts" / name, scripts / name)
                    (binaries / "swift").write_text("""#!/bin/bash
printf '%s\\n' "$PWD" "$*" > "$BENCH_CONTEXT"
if [ "$BENCH_TEST" = error ]; then exit 3; fi
if [ "$BENCH_TEST" != empty ]; then printf '%s\\n' "$BENCH_BIN"; fi
""")
                    (binaries / "swiftc").write_text("""#!/bin/bash
printf '%s\\n' "$@" > "$BENCH_ARGS"
while [ "$1" != -o ]; do shift; done
cat > "$2" <<'PROBE'
#!/bin/bash
printf '%s\\n' "$MD2_BENCH_BUNDLE" > "$BENCH_RUN"
PROBE
chmod +x "$2"
""")
                    for binary in binaries.iterdir():
                        binary.chmod(0o755)
                    paths = {key: sandbox / key for key in ["BENCH_CONTEXT", "BENCH_ARGS", "BENCH_RUN"]}
                    queried = old if location == "old" else new
                    env = dict(os.environ, PATH=f"{binaries}:{os.environ['PATH']}",
                               BENCH_TEST=location, BENCH_BIN=str(queried), **{key: str(val) for key, val in paths.items()})
                    result = subprocess.run(["/bin/bash", str(scripts / script), str(alternate), str(output)],
                                            cwd=sandbox, env=env, capture_output=True, text=True, check=False)
                    self.assertEqual(paths["BENCH_CONTEXT"].read_text().splitlines(),
                                     [str(checkout), "build -c debug --show-bin-path"])
                    if location in {"old", "new", "both"}:
                        self.assertEqual(result.returncode, 0, result.stderr)
                        arguments = paths["BENCH_ARGS"].read_text().splitlines()
                        require_macos_target(arguments)
                        self.assertIn(str(sources / "Core.swift"), arguments)
                        self.assertEqual(paths["BENCH_RUN"].read_text().strip(), str(queried / "MD2_MD2Core.bundle"))
                        self.assertIn('environment["MD2_BENCH_BUNDLE"]', (output / "BundleAccessor.swift").read_text())
                    else:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn("swift build -c debug", result.stderr)
                        self.assertFalse(paths["BENCH_ARGS"].exists())

    def test_missing_old_and_repeated_benchmark_targets_are_rejected(self):
        target = ["-target", "arm64-apple-macosx26.0"]
        for invalid in ([], ["-target"], ["-target", "arm64-apple-macosx15.0"], target * 2):
            with self.subTest(arguments=invalid), self.assertRaises(AssertionError):
                require_macos_target(["-O", *invalid])
