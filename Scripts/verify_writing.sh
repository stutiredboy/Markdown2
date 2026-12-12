#!/bin/bash
# Focused writing and reading checks. Use an unlocked desktop with Accessibility
# permission, as for Scripts/functional_test.sh --gui. No global defaults writes.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .audit
out="$(mktemp -d "$PWD/.audit/writing.XXXXXX")"
echo "Writing checks and preview snapshots: $out"
swift test --filter 'WritingWorkflowTests|MarkdownParagraphTests|MarkdownFormatCommandTests|MarkdownEditingTests|AppSettingsPresentationModeTests|RecentDocumentsModelTests' \
    2>&1 | tee "$out/source.log"
for suite in WritingWorkflowTests MarkdownParagraphTests MarkdownFormatCommandTests MarkdownEditingTests AppSettingsPresentationModeTests RecentDocumentsModelTests; do
    grep -Fq "Suite $suite passed" "$out/source.log" || { echo "Missing test suite: $suite" >&2; exit 1; }
done

# Pass Keyboard Navigation to this AppKit test host only. With the system
# default off, WebKit otherwise skips formula buttons while tabbing.
bundle="$(swift build --show-bin-path)/MD2CoreTests.xctest"
tests=(
    FocusModeGUITests
    MarkdownEditingGUITests
    DirectFormulaEditingGUITests
    PreviewFootnoteGUITests
    MenuLanguageGUITests/testFocusModeFunctionKeyAndMenuActIndependentlyOfTypewriterScrolling
    RecentDocumentsMenuGUITests/testReopenClosedFileWorksAfterLastWindowAndClearsWithRecents
)
selection="$(IFS=,; echo "${tests[*]/#/MD2CoreTests.}")"
MD2_RUN_GUI_TESTS=1 MD2_INTERACTION_EVIDENCE_DIR="$out" \
    xcrun xctest -AppleKeyboardUIMode 2 -XCTest "$selection" "$bundle" 2>&1 | tee "$out/native.log"
python3 Scripts/check_test_skips.py "$out/native.log" .github/gui-expected-skips.txt
for test in "${tests[@]}"; do
    # A misspelled XCTest filter can return success without running any test.
    grep -F "Test Case '-[MD2CoreTests.${test/\// }" "$out/native.log" | grep -F "passed (" >/dev/null \
        || { echo "No passing case for $test" >&2; exit 1; }
done
test -s "$out/footnote-bilingual.png"
echo "Writing checks passed. Logs: $out"
