#!/usr/bin/env python3
"""Plan PR 109's isolated XCTest jobs and verify their outer log coverage."""
import argparse
from collections import Counter
import hashlib
from pathlib import Path
import re
import sys

from check_test_skips import CASE, ROOT_SUITES, SUITE, identifier, load_manifest


LINK = "MD2CoreTests.NarrowPreviewGUITests/testBareHashAndAutomaticLinkWrapAndCopyWithoutPageOverflow"
CODE = "MD2CoreTests.NarrowPreviewGUITests/testLongInlineHashWrapsAndCopiesExactlyWhileWideBlocksScrollLocally"
COPY_TESTS = {"gui-copy-link": LINK, "gui-copy-code": CODE}
SAMPLES = {"gui-copy-link": ("bare", "link"), "gui-copy-code": ("code",)}
PASTE_TESTS = {
    "gui-paste-menu": "MD2CoreTests.RecentDocumentsMenuGUITests/testPasteMenusFollowSourceFindSettingsAndPlainShortcut",
    "gui-paste-source": "MD2CoreTests.RecentDocumentsMenuGUITests/testPasteSourceCommandsUndoFallbackAndReadSplitBoundaries",
    "gui-paste-table": "MD2CoreTests.RecentDocumentsMenuGUITests/testStructuredPasteTableColumnsKeepCRLFAndIndependentUndo",
}
FOCUS_TESTS = {
    "gui-find-close": "MD2CoreTests.NativeWritingPolishGUITests/testChangingTypewriterScrollingKeepsNativeFindEditingAtNarrowWidths",
    "gui-iframe": "MD2CoreTests.PreviewContextMenuGUITests/testSuppressedMainFrameContextCannotAuthorizeAnIframeMenuAtTheSamePoint",
    "gui-scroll-audit": "MD2CoreTests.PreviewScrollTrackProbeTests/testAuditForgeries",
}
ISOLATED = {**COPY_TESTS, **PASTE_TESTS, **FOCUS_TESTS}
PARTS = ("gui-tests", *ISOLATED)
BASELINE = "673a221c746ea340b30c92a41b35a43c22cdfde80e238fdf8537d2862b7460cf"
PREVIEW = re.compile(r"^MD2_PREVIEW sample=(\w+) intent=(\w+) stage=([\w-]+)$")
CLOSED = re.compile(r"^MD2_PREVIEW_CLOSE sample=(\w+) verified=true$")
STAGES = ("planned", "acquiredHosted", "dispatched", "verified", "closed")
PASTE_WRITES = {"gui-paste-menu": 1, "gui-paste-source": 6, "gui-paste-table": 1}
PASTE_HOST = re.compile(r"^MD2_NATIVE phase=(setup|launch|teardown)\b")


def manifest_text(tests):
    return "".join(f"{test}\n" for test in sorted(tests))


def baseline_manifest(manifest):
    all_tests = load_manifest(manifest)
    digest = hashlib.sha256(manifest_text(all_tests).encode("utf-8")).hexdigest()
    if digest != BASELINE:
        raise ValueError(f"Unexpected complete XCTest manifest: sha256={digest} count={len(all_tests)}")
    return all_tests, digest


def selection(part, all_tests):
    isolated = set(ISOLATED.values())
    if len(isolated) != len(ISOLATED) or not isolated < all_tests:
        raise ValueError("Expected eight distinct isolated methods and a nonempty ordinary XCTest group")
    groups = {"gui-tests": all_tests - isolated, **{key: {name} for key, name in ISOLATED.items()}}
    if sum((Counter(group) for group in groups.values()), Counter()) != Counter(all_tests):
        raise ValueError("XCTest groups do not cover the complete manifest exactly once")
    if part not in groups:
        raise ValueError(f"Unknown XCTest part: {part}")
    return groups[part]


def plan(part, manifest, output, patterns=None):
    all_tests, digest = baseline_manifest(manifest)
    selected = selection(part, all_tests)
    Path(output).write_text(manifest_text(selected), encoding="utf-8")
    if patterns is not None:
        targets = all_tests - selected if part == "gui-tests" else selected
        Path(patterns).write_text("".join(f"^{name.replace('.', '[.]')}$\n" for name in sorted(targets)),
                                  encoding="utf-8")
    print(f"XCTest manifest sha256={digest} all={len(all_tests)} part={part} expected={len(selected)}")
    return 0


def verify(part, manifest, log, all_manifest):
    all_tests, _ = baseline_manifest(all_manifest)
    expected = load_manifest(manifest)
    if expected != selection(part, all_tests):
        raise ValueError(f"Manifest does not match {part}")
    return verify_log(part, expected, log)


def paste_evidence(part):
    method = PASTE_TESTS[part].split("/")[1] + "()"
    stages = (["entry"] + ["writeBefore", "cleared", "writeAfter", "consumeBefore", "consumeAfter"] * PASTE_WRITES[part]
              + ["restoreBefore", "restoreCleared", "restoreAfter", "teardown"])
    return ["MD2_NATIVE phase=setup cleanGuardDomain=true",
            f"MD2_CLIPBOARD method={method} phase=entry result=equal",
            "MD2_NATIVE phase=launch bundleMatches=true binaryMatches=true live=true",
            *[f"MD2_CLIPBOARD method={method} phase={stage} result=equal" for stage in stages[1:]],
            "MD2_NATIVE phase=teardown exited=true temporaryRootRemoved=true cleanGuardDomain=true",
            "MD2_CLIPBOARD method=recentDocumentsTeardown phase=hostClose result=equal"]


def verify_log(part, expected, log):
    suites = []
    outer_rounds = 0
    starts, ends = Counter(), Counter()
    preview = []
    paste = []
    active_case = None
    with open(log, encoding="utf-8", errors="replace") as handle:
        for raw in handle:
            line = raw.strip()
            if event := SUITE.match(line):
                name, state = event["suite"], event["state"]
                if state == "started":
                    if not suites:
                        if name not in ROOT_SUITES:
                            raise ValueError("Missing outer XCTest suite")
                        outer_rounds += 1
                    suites.append(name)
                else:
                    if not suites or suites.pop() != name:
                        raise ValueError("Unmatched XCTest suite completion")
                    if not suites and state != "passed":
                        raise ValueError("Outer XCTest round failed")
                continue
            level = sum(name in ROOT_SUITES for name in suites)
            if part in PASTE_TESTS and (line.startswith("MD2_CLIPBOARD ") or PASTE_HOST.match(line)):
                if level != 1 or active_case != PASTE_TESTS[part]:
                    raise ValueError("Paste lifecycle evidence outside its outer XCTest case")
                paste.append(line)
            if level != 1:
                continue
            if event := CASE.match(line):
                test_id, state = identifier(event), event["state"]
                if state == "started":
                    if active_case is not None:
                        raise ValueError(f"XCTest start before {active_case} completed")
                    active_case = test_id
                    starts[test_id] += 1
                else:
                    if active_case != test_id or state == "failed" or (part in ISOLATED and state != "passed"):
                        raise ValueError(f"Unexpected XCTest completion: {test_id} {state}")
                    active_case = None
                    ends[test_id] += 1
            elif part in COPY_TESTS:
                if event := PREVIEW.fullmatch(line):
                    sample, intent, stage = event.groups()
                    if active_case != COPY_TESTS[part] or intent != "hosted" or stage.startswith("stop-"):
                        raise ValueError("Unexpected or stopped hosted copy")
                    if stage in STAGES:
                        preview.append((sample, stage))
                    elif sample not in SAMPLES[part]:
                        raise ValueError("Unexpected hosted copy sample")
                elif event := CLOSED.fullmatch(line):
                    if active_case != COPY_TESTS[part]:
                        raise ValueError("Hosted close outside its XCTest case")
                    preview.append((event[1], "closed"))
    if suites or outer_rounds != 1 or active_case is not None:
        raise ValueError("Expected exactly one complete outer XCTest round")
    for label, observed in (("start", starts), ("end", ends)):
        if observed != Counter(expected):
            wrong = sorted(test for test in expected | observed.keys() if observed[test] != int(test in expected))
            raise ValueError(f"Incorrect XCTest {label} coverage: {', '.join(wrong)}")
    if part in COPY_TESTS and preview != [(sample, stage) for sample in SAMPLES[part] for stage in STAGES]:
        raise ValueError("Incomplete, duplicate or out-of-order hosted copy evidence")
    if part in PASTE_TESTS and paste != paste_evidence(part):
        raise ValueError("Incomplete, duplicate or out-of-order hosted paste lifecycle")
    print(f"{part}: verified {len(expected)} unique XCTest methods")
    return 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="operation", required=True)
    planner = commands.add_parser("plan")
    checker = commands.add_parser("verify")
    for command in (planner, checker):
        command.add_argument("part", choices=PARTS)
        command.add_argument("manifest")
    planner.add_argument("output")
    planner.add_argument("--patterns")
    checker.add_argument("log")
    checker.add_argument("--all-tests", required=True)
    args = parser.parse_args()
    try:
        if args.operation == "plan":
            sys.exit(plan(args.part, args.manifest, args.output, args.patterns))
        sys.exit(verify(args.part, args.manifest, args.log, args.all_tests))
    except (OSError, ValueError) as error:
        sys.exit(str(error))
