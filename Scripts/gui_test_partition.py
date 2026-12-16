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
PARTS = ("gui-tests", *COPY_TESTS)
PREVIEW = re.compile(r"^MD2_PREVIEW sample=(\w+) intent=(\w+) stage=([\w-]+)$")
CLOSED = re.compile(r"^MD2_PREVIEW_CLOSE sample=(\w+) verified=true$")
STAGES = ("planned", "acquiredHosted", "dispatched", "verified", "closed")


def manifest_text(tests):
    return "".join(f"{test}\n" for test in sorted(tests))


def plan(part, manifest, output):
    all_tests = load_manifest(manifest)
    copy_tests = set(COPY_TESTS.values())
    if not copy_tests <= all_tests or all_tests == copy_tests:
        raise ValueError("Expected both isolated copy methods and a nonempty ordinary XCTest group")
    selected = {COPY_TESTS[part]} if part in COPY_TESTS else all_tests - copy_tests
    Path(output).write_text(manifest_text(selected), encoding="utf-8")
    digest = hashlib.sha256(manifest_text(all_tests).encode("utf-8")).hexdigest()
    print(f"XCTest manifest sha256={digest} all={len(all_tests)} part={part} expected={len(selected)}")
    return 0


def verify(part, manifest, log):
    expected = load_manifest(manifest)
    if part in COPY_TESTS and expected != {COPY_TESTS[part]}:
        raise ValueError(f"Manifest does not match {part}")
    if part == "gui-tests" and expected & set(COPY_TESTS.values()):
        raise ValueError(f"Manifest does not match {part}")
    suites = []
    outer_rounds = 0
    starts, ends = Counter(), Counter()
    preview = []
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
            if sum(name in ROOT_SUITES for name in suites) != 1:
                continue
            if event := CASE.match(line):
                test_id, state = identifier(event), event["state"]
                if state == "started":
                    if active_case is not None:
                        raise ValueError(f"XCTest start before {active_case} completed")
                    active_case = test_id
                    starts[test_id] += 1
                else:
                    if active_case != test_id or state == "failed" or (part in COPY_TESTS and state != "passed"):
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
    print(f"{part}: verified {len(expected)} unique XCTest methods")
    return 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("plan", "verify"))
    parser.add_argument("part", choices=PARTS)
    parser.add_argument("manifest")
    parser.add_argument("output_or_log")
    args = parser.parse_args()
    try:
        operation = plan if args.operation == "plan" else verify
        sys.exit(operation(args.part, args.manifest, args.output_or_log))
    except (OSError, ValueError) as error:
        sys.exit(str(error))
