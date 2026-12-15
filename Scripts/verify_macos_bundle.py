"""Check the deployment floor of an Apple silicon Markdown2 build."""

import argparse
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
from xml.parsers.expat import ExpatError


def verify_load_commands(binary, architectures, output):
    if architectures.split() != ["arm64"]:
        raise ValueError("expected exactly one arm64 slice")

    header, _, commands = output.partition("\n")
    if header not in (f"{binary}:", f"{binary} (architecture arm64):"):
        raise ValueError("missing arm64 load command header")
    blocks = re.split(r"(?m)^Load command ([0-9]+)[ \t]*\n", commands)
    if blocks[0].strip() or len(blocks) == 1:
        raise ValueError("missing Mach-O load commands")

    build_versions = []
    for index, (number, block) in enumerate(zip(blocks[1::2], blocks[2::2])):
        names = re.findall(r"(?m)^[ \t]+cmd[ \t]+(\S+)[ \t]*$", block)
        if int(number) != index or len(names) != 1 or re.search(r"(?m)^\S.*:[ \t]*$", block):
            raise ValueError("invalid Mach-O load command or unexpected slice")
        if names[0].startswith("LC_VERSION_MIN_"):
            raise ValueError("unexpected legacy minimum version command")
        if names[0] == "LC_BUILD_VERSION":
            build_versions.append(block)
    if len(build_versions) != 1:
        raise ValueError("expected exactly one LC_BUILD_VERSION")

    fields = re.findall(
        r"(?m)^[ \t]+(cmdsize|platform|minos|sdk|ntools)[ \t]+(\S+)[ \t]*$",
        build_versions[0],
    )
    if len(fields) != 5 or len(dict(fields)) != 5:
        raise ValueError("missing or repeated build version field")
    version = dict(fields)
    if version["platform"] not in ("1", "MACOS"):
        raise ValueError("expected macOS build platform")
    if not re.fullmatch(r"26\.0(?:\.0)?", version["minos"]):
        raise ValueError("expected macOS 26.0 Mach-O deployment floor")
    if not version["cmdsize"].isdigit() or not version["ntools"].isdigit():
        raise ValueError("invalid build version command size or tool count")
    if int(version["cmdsize"]) != 24 + 8 * int(version["ntools"]):
        raise ValueError("invalid build version command size")


def verify_binary(binary, tool_output):
    if not binary.is_file() or not os.access(binary, os.X_OK):
        raise ValueError("missing or non-executable Mach-O file")
    binary = binary.resolve()
    architectures = tool_output(["xcrun", "lipo", "-archs", str(binary)])
    commands = tool_output(["xcrun", "otool", "-arch", "all", "-l", str(binary)])
    verify_load_commands(binary, architectures, commands)


def verify_app(app, tool_output):
    app = app.resolve()
    info = app / "Contents/Info.plist"
    binary = app / "Contents/MacOS/Markdown2"
    if info.resolve() != info or binary.resolve() != binary:
        raise ValueError("expected plist and executable inside the app at their declared paths")
    with info.open("rb") as stream:
        plist = plistlib.load(stream)
    if not isinstance(plist, dict) or plist.get("LSMinimumSystemVersion") != "26.0":
        raise ValueError("expected LSMinimumSystemVersion string 26.0")
    if plist.get("CFBundleExecutable") != "Markdown2":
        raise ValueError("expected CFBundleExecutable Markdown2")
    verify_binary(binary, tool_output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("--app", type=Path)
    target.add_argument("--binary", type=Path)
    args = parser.parse_args()

    def tool_output(command):
        return subprocess.check_output(command, text=True)

    try:
        if args.app is not None:
            verify_app(args.app, tool_output)
        else:
            verify_binary(args.binary, tool_output)
    except (OSError, ValueError, plistlib.InvalidFileException, ExpatError,
            subprocess.CalledProcessError) as error:
        print(f"macOS bundle verification failed: {error}", file=sys.stderr)
        return 1
    print("Verified arm64 Mach-O macOS 26.0 deployment floor"
          + (" and bundle plist" if args.app is not None else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
