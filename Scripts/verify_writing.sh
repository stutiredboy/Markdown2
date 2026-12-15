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
if ! swift test list --skip-build --disable-swift-testing > "$out/all-xctest"; then
    echo "Could not enumerate XCTest cases" >&2
    exit 1
fi
manifest="$out/native.expected"
: > "$manifest"
for test in "${tests[@]}"; do
    case "$test" in
        */*) grep -Fx "MD2CoreTests.$test" "$out/all-xctest" >> "$manifest" ;;
        *) grep -E "^MD2CoreTests\.$test/test[[:alnum:]_]+$" "$out/all-xctest" >> "$manifest" ;;
    esac
done
if MD2_RUN_GUI_TESTS=1 MD2_INTERACTION_EVIDENCE_DIR="$out" \
    xcrun xctest -AppleKeyboardUIMode 2 -XCTest "$selection" "$bundle" 2>&1 | tee "$out/native.log"; then
    rc=("${PIPESTATUS[@]}")
else
    rc=("${PIPESTATUS[@]}")
fi
check_rc=0
python3 Scripts/check_test_skips.py "$out/native.log" .github/gui-expected-skips.txt --expected-tests "$manifest" || check_rc=$?
while IFS= read -r test; do
    # A misspelled XCTest filter can return success without running any test.
    grep -F "Test Case '-[${test/\// }]' passed (" "$out/native.log" >/dev/null \
        || { echo "No passing case for $test" >&2; check_rc=1; }
done < "$manifest"
for screenshot in footnote-bilingual footnote-NSAppearanceNameAqua footnote-NSAppearanceNameDarkAqua; do
    test -s "$out/$screenshot.png" || { echo "Missing $screenshot.png in $out" >&2; check_rc=1; }
done
if [ "${rc[0]}" -ne 0 ]; then exit "${rc[0]}"; fi
if [ "${rc[1]}" -ne 0 ]; then exit "${rc[1]}"; fi
if [ "$check_rc" -ne 0 ]; then exit "$check_rc"; fi
echo "Writing checks passed. Logs: $out"
