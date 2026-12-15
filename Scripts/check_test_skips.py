#!/usr/bin/env python3
"""Verify complete XCTest rounds and check skip reasons against an allowlist."""
import argparse
import re
import sys
from dataclasses import dataclass, field

TEST_ID = re.compile(r"MD2CoreTests\.[A-Za-z0-9_]+/test[A-Za-z0-9_]+")
CASE = re.compile(r"^\s*Test Case '-\[(?P<suite>[\w.]+) (?P<test>\w+)\]' (?P<state>started|passed|failed|skipped)\b")
SKIP_REASON = re.compile(r": -\[(?P<suite>[\w.]+) (?P<test>\w+)\] : Test skipped(?: - (?P<reason>.*))?$")
SUITE = re.compile(r"^\s*Test Suite '(?P<suite>[^']+)' (?P<state>started|passed|failed)\b")
SUMMARY = re.compile(r"^\s*Executed (?P<total>\d+) tests?, with (?:\d+ tests? skipped and )?(?P<failures>\d+) failures?\b")
ROOT_SUITES = {"All tests", "Selected tests"}


def identifier(match):
    return f"{match['suite']}/{match['test']}"


def load_allowlist(path):
    entries = {}
    with open(path, encoding="utf-8") as handle:
        for number, raw in enumerate(handle, start=1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            test_id, separator, reason = (part.strip() for part in line.partition("|"))
            if not separator or not TEST_ID.fullmatch(test_id) or not reason:
                raise ValueError(f"{path}:{number}: expected 'Suite/test | reason prefix', got: {line}")
            if test_id in entries:
                raise ValueError(f"{path}:{number}: duplicate entry for {test_id}")
            entries[test_id] = reason
    return entries


def load_manifest(path):
    tests = set()
    with open(path, encoding="utf-8") as handle:
        for number, raw in enumerate(handle, start=1):
            test_id = raw.strip()
            if not TEST_ID.fullmatch(test_id):
                raise ValueError(f"{path}:{number}: invalid test ID: {test_id!r}")
            if test_id in tests:
                raise ValueError(f"{path}:{number}: duplicate test ID: {test_id}")
            tests.add(test_id)
    if not tests:
        raise ValueError(f"{path}: empty expected-test list")
    return tests


@dataclass
class Round:
    started: set = field(default_factory=set)
    terminal: dict = field(default_factory=dict)
    failed: bool = False

    def completed(self, summary, expected):
        problems = []
        total = int(summary["total"])
        failures = int(summary["failures"])
        if total == 0 or not self.terminal:
            problems.append("XCTest executed 0 tests or recorded no case completion")
        if self.failed or failures:
            problems.append(f"XCTest reported a failed round ({failures} failures)")
        if len(self.terminal) != total:
            problems.append(f"XCTest reported {total} tests but recorded {len(self.terminal)} unique completions")
        terminal = set(self.terminal)
        for pending in sorted(self.started - terminal):
            problems.append(f"Test started but did not complete: {pending}")
        for unstarted in sorted(terminal - self.started):
            problems.append(f"Test completed without a start: {unstarted}")
        if expected is not None:
            problems.extend(f"Missing test: {name}" for name in sorted(expected - terminal))
            problems.extend(f"Unexpected test: {name}" for name in sorted(terminal - expected))
        return problems


def inspect(handle, expected):
    suites = []
    active = None
    awaiting_summary = None
    problems = []
    rounds = 0
    skipped = []
    pending_reasons = set()
    for raw in handle:
        line = raw.rstrip("\r\n")
        if awaiting_summary is not None and line.strip():
            if summary := SUMMARY.match(line):
                rounds += 1
                problems.extend(awaiting_summary.completed(summary, expected))
                awaiting_summary = None
                continue
            problems.append("Missing outer XCTest summary after suite completion")
            awaiting_summary = None

        if event := SUITE.match(line):
            name, state = event["suite"], event["state"]
            if state == "started":
                if not suites and name in ROOT_SUITES:
                    active = Round()
                suites.append(name)
            elif suites and suites[-1] == name:
                suites.pop()
                if not suites and active is not None:
                    active.failed = state == "failed"
                    awaiting_summary = active
                    active = None
            elif active is not None:
                problems.append(f"Unmatched XCTest suite completion: {name}")
            continue

        # Child test hosts can print their own suite totals and decisions while
        # a parent case is running. Only the outer round supplies completion.
        level = sum(suite in ROOT_SUITES for suite in suites)
        if reason := SKIP_REASON.search(line):
            test_id = identifier(reason)
            skipped.append((test_id, reason["reason"] or ""))
            pending_reasons.add((level, test_id))
        elif event := CASE.match(line):
            test_id, state = identifier(event), event["state"]
            key = (level, test_id)
            if state == "started":
                pending_reasons.discard(key)
            elif state == "skipped" and key not in pending_reasons:
                skipped.append((test_id, ""))
            if state != "started":
                pending_reasons.discard(key)
            if active is None or level != 1:
                continue
            if state == "started":
                active.started.add(test_id)
            elif active.terminal.get(test_id) != "failed":
                active.terminal[test_id] = state

    if active is not None:
        problems.append("Outer XCTest suite did not complete")
    if awaiting_summary is not None:
        problems.append("Missing outer XCTest summary after suite completion")
    if not rounds:
        problems.append("No completed XCTest round")
    return problems, skipped


def main(log_path, allowlist_path, expected_tests=None):
    allowed = load_allowlist(allowlist_path)
    expected = load_manifest(expected_tests) if expected_tests is not None else None
    with open(log_path, encoding="utf-8", errors="replace") as handle:
        problems, skipped = inspect(handle, expected)
    unexpected = []
    for test_id, reason in skipped:
        prefix = allowed.get(test_id)
        if prefix is None or not reason.startswith(prefix):
            shown = reason or "(no reason given)"
            expected_reason = f" (allowed only with reason starting: {prefix})" if prefix else ""
            unexpected.append(f"  {test_id}: {shown}{expected_reason}")
    observed = {test_id for test_id, _ in skipped}
    for test_id in sorted(set(allowed) - observed):
        print(f"note: expected skip did not occur: {test_id}")
    print(f"{len(skipped)} skipped, {len(skipped) - len(unexpected)} expected")
    if unexpected:
        print("Unexpected skips:")
        print("\n".join(unexpected))
    for problem in problems:
        print(f"{log_path}: {problem}")
    return 1 if problems or unexpected else 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log")
    parser.add_argument("allowlist")
    parser.add_argument("--expected-tests")
    args = parser.parse_args()
    try:
        sys.exit(main(args.log, args.allowlist, args.expected_tests))
    except (OSError, ValueError) as error:
        sys.exit(str(error))
