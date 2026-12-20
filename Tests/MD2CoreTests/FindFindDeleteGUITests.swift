import AppKit
import SwiftUI
import WebKit
import XCTest
import MD2Core
@testable import MD2App

/// GUI-gated verification for the find reveal/delete fix and find-mode
/// responsiveness. Plain `swift test` skips these (`MD2_RUN_GUI_TESTS` unset)
/// and CI's `gui-tests` job runs them; run locally with
/// `MD2_RUN_GUI_TESTS=1 swift test --filter FindFindDeleteGUITests`.
///
/// These need a GUI session: the delete test drives a real key window and first
/// responder (the find query field owns focus until the user clicks into the
/// editor, so the delete path only runs with the editor focused), and the
/// benchmark times the real highlight repaint, which needs layout.
final class FindFindDeleteGUITests: XCTestCase {
    @MainActor
    func testClosingFindRestoresSyntaxAndHiddenNavigationKeepsItsPlace() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
                          "Set MD2_RUN_GUI_TESTS=1 to run this source Find test.")
        let source = "> hit\n\n[hit](url)\n\n`hit`"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).md")
        try source.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let harness = InteractionTestWindow()
        defer { harness.close() }
        harness.store.open(url)
        harness.host(ContentView(document: harness.store, settings: harness.settings, onOpen: {}))
        let editor = try XCTUnwrap(harness.store.editorSession.textView)
        let layout = try XCTUnwrap(editor.layoutManager)
        let matches = TextSearch.matches(of: "hit", in: source)
        guard matches.count == 3 else { return XCTFail("The fixture must have three hits") }

        harness.store.requestFind(.show)
        harness.spin(until: { harness.queryField != nil })
        try harness.enterQuery("hit")
        harness.spin(until: { editor.selectedRange().location == matches[0].upperBound })
        harness.store.requestFind(.next)
        harness.spin(until: { editor.selectedRange().location == matches[1].upperBound })
        XCTAssertEqual(editor.selectedRange(), NSRange(location: matches[1].upperBound, length: 0))
        XCTAssertTrue(matches.allSatisfy { layout.hasTemporaryColor(at: $0.location) })
        try harness.press(.closeFind)
        XCTAssertFalse((0..<source.utf16.count).contains(where: layout.hasTemporaryColor))
        XCTAssertTrue(editor.performKeyEquivalent(with: harness.findKey()))
        harness.spin(until: { editor.selectedRange().location == matches[2].upperBound })
        XCTAssertEqual(editor.selectedRange(), NSRange(location: matches[2].upperBound, length: 0))
        XCTAssertTrue(layout.hasTemporaryColor(at: matches[2].location))
        XCTAssertNil(harness.queryField)

        harness.store.requestMode(.read)
        harness.spin(until: { editor.window == nil })
        XCTAssertNil(editor.window)
        harness.store.requestMode(.write)
        harness.spin(until: { editor.window === harness.window })
        XCTAssertIdentical(editor.window, harness.window)
        // Watch past the 150 ms debounce so a restored query cannot repaint
        // the source immediately after the new host cleared it.
        harness.spin(until: { layout.hasTemporaryColor(at: matches[0].location) }, timeout: 0.4)
        XCTAssertFalse((0..<source.utf16.count).contains(where: layout.hasTemporaryColor))
        XCTAssertFalse(harness.store.isDirty)
        XCTAssertFalse(harness.store.undoManager.canUndo)
    }

    @MainActor
    func testEscapeClearsHiddenFindHighlightsInWriteAndSplit() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
                          "Set MD2_RUN_GUI_TESTS=1 to run this source Find test.")
        let source = "hit one\n\nhit two\n\nhit three"
        let matches = TextSearch.matches(of: "hit", in: source)
        guard matches.count == 3 else { return XCTFail("The fixture must have three hits") }
        let offsets = 0..<source.utf16.count
        for mode in [EditorMode.split, .write] {
            let harness = InteractionTestWindow()
            defer { harness.close() }
            harness.settings.newDocumentMode = mode
            harness.store.text = source
            harness.host(ContentView(document: harness.store, settings: harness.settings, onOpen: {}))
            let editor = try XCTUnwrap(harness.store.editorSession.textView)
            let layout = try XCTUnwrap(editor.layoutManager)
            let escape = try escapeKey(in: harness.window)
            XCTAssertTrue(harness.window.makeFirstResponder(editor))
            harness.store.requestFind(.show)
            harness.spin(until: { harness.queryField != nil })
            try harness.enterQuery("hit")
            harness.spin(until: { editor.selectedRange().location == matches[0].upperBound })
            XCTAssertTrue(matches.allSatisfy { layout.hasTemporaryColor(at: $0.location) })
            XCTAssertTrue(harness.window.makeFirstResponder(editor))
            editor.keyDown(with: escape)
            harness.spin(until: { harness.queryField == nil })
            XCTAssertNil(harness.queryField)
            XCTAssertFalse(offsets.contains(where: layout.hasTemporaryColor))

            // Each new shortcut must resume at the match left by the last Escape.
            for (previous, index) in [(false, 1), (false, 2), (true, 1)] {
                XCTAssertTrue(editor.performKeyEquivalent(with: harness.findKey(previous: previous)))
                let caret = NSRange(location: matches[index].upperBound, length: 0)
                harness.spin(until: { editor.selectedRange() == caret })
                XCTAssertEqual(editor.selectedRange(), caret)
                XCTAssertTrue(matches.allSatisfy { layout.hasTemporaryColor(at: $0.location) })
                XCTAssertNil(harness.queryField)
                editor.keyDown(with: escape)
                harness.spin(until: { editor.window == nil || !offsets.contains(where: layout.hasTemporaryColor) })
                XCTAssertFalse(offsets.contains(where: layout.hasTemporaryColor), mode.rawValue)
                XCTAssertEqual(editor.selectedRange(), caret)
                let window = try XCTUnwrap(editor.window, mode.rawValue)
                XCTAssertIdentical(window, harness.window)
                XCTAssertIdentical(window.firstResponder, editor)
                XCTAssertEqual(harness.descendants(WKWebView.self).isEmpty, mode == .write)
                XCTAssertNil(harness.queryField)
            }

            editor.keyDown(with: escape)
            if mode == .write {
                harness.spin(until: { editor.window == nil && !harness.descendants(WKWebView.self).isEmpty })
                XCTAssertNil(editor.window)
                XCTAssertFalse(harness.descendants(WKWebView.self).isEmpty)
            } else {
                harness.spin()
                XCTAssertIdentical(editor.window, harness.window)
                XCTAssertFalse(harness.descendants(WKWebView.self).isEmpty)
            }
        }
    }

    @MainActor
    func testEscapeAfterHiddenNavigationWithoutPaintGoesStraightToRead() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
                          "Set MD2_RUN_GUI_TESTS=1 to run this source Find test.")
        for query in ["missing", "(?=hit)"] {
            let harness = InteractionTestWindow()
            defer { harness.close() }
            harness.store.text = "hit hit"
            let find = harness.store.editorSession.find
            find.usesRegex = true
            harness.host(ContentView(document: harness.store, settings: harness.settings, onOpen: {}))
            let editor = try XCTUnwrap(harness.store.editorSession.textView)
            harness.store.requestFind(.show)
            harness.spin(until: { harness.queryField != nil })
            try harness.enterQuery(query)
            harness.spin(until: { find.regexStatus == .ready })
            XCTAssertEqual(find.regexStatus, .ready)
            try harness.press(.closeFind)
            XCTAssertTrue(editor.performKeyEquivalent(with: harness.findKey()))
            if query == "(?=hit)" {
                harness.spin(until: { editor.selectedRange().location == 4 })
                XCTAssertEqual(editor.selectedRange(), NSRange(location: 4, length: 0))
            }
            let layout = try XCTUnwrap(editor.layoutManager)
            XCTAssertFalse((0..<editor.string.utf16.count).contains(where: layout.hasTemporaryColor))
            XCTAssertNil(harness.queryField)
            editor.keyDown(with: try escapeKey(in: harness.window))
            harness.spin(until: { editor.window == nil && !harness.descendants(WKWebView.self).isEmpty })
            XCTAssertNil(editor.window, query)
            XCTAssertFalse(harness.descendants(WKWebView.self).isEmpty, query)
        }
    }

    @MainActor
    func testClosingReadFindPreventsHighlightsWhenSwitchingToWrite() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
                          "Set MD2_RUN_GUI_TESTS=1 to run this preview Find test.")
        let source = "hit one\n\nhit two\n\nhit three"
        for useEscape in [true, false] {
            let harness = InteractionTestWindow()
            defer { harness.close() }
            harness.settings.newDocumentMode = .read
            harness.store.text = source
            harness.host(ContentView(document: harness.store, settings: harness.settings, onOpen: {}))
            harness.spin(until: { !harness.descendants(WKWebView.self).isEmpty })
            let web = try XCTUnwrap(harness.descendants(WKWebView.self).first)
            harness.store.requestFind(.show)
            harness.spin(until: { harness.queryField != nil })
            try harness.enterQuery("hit")
            try harness.waitForPage("\(PreviewFindRanges.count) === 3", in: web, context: "Read found all three hits")
            if useEscape {
                XCTAssertTrue(web.performKeyEquivalent(with: try escapeKey(in: harness.window)))
                harness.spin(until: { harness.queryField == nil })
                XCTAssertNil(harness.queryField)
            } else {
                try harness.press(.closeFind)
            }

            harness.store.requestMode(.write)
            harness.spin(until: { harness.store.editorSession.textView?.window === harness.window && web.window == nil })
            let editor = try XCTUnwrap(harness.store.editorSession.textView)
            XCTAssertIdentical(editor.window, harness.window)
            XCTAssertNil(web.window)
            XCTAssertEqual(editor.string, source)
            let layout = try XCTUnwrap(editor.layoutManager)
            // Watch the entire source past the 150 ms query rebuild.
            let offsets = 0..<source.utf16.count
            harness.spin(until: { offsets.contains(where: layout.hasTemporaryColor) }, timeout: 0.4)
            XCTAssertFalse(offsets.contains(where: layout.hasTemporaryColor), "useEscape = \(useEscape)")
            XCTAssertNil(harness.queryField)

            // Dismissal suppresses the paint but preserves the query for Cmd-G.
            XCTAssertTrue(editor.performKeyEquivalent(with: harness.findKey()))
            harness.spin(until: { layout.hasTemporaryColor(at: 0) })
            XCTAssertTrue(layout.hasTemporaryColor(at: 0))
            XCTAssertNil(harness.queryField)
        }
    }

    @MainActor
    private func escapeKey(in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
    }

    @MainActor
    func testBackspaceAfterRevealDeletesOneCharacterInKeyWindow() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
            "Set MD2_RUN_GUI_TESTS=1 to run this find/delete GUI test."
        )
        _ = NSApplication.shared

        var modelText = "pre abc post"
        let coordinator = MarkdownEditorView.Coordinator(
            text: Binding(get: { modelText }, set: { modelText = $0 })
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        // ARC owns the window; the default `true` makes `close()` release it again.
        window.isReleasedWhenClosed = false
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 380, height: 280))
        textView.isRichText = false
        textView.string = modelText
        window.contentView = textView
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        coordinator.updateFind(query: "abc", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)
        // Reveal leaves the caret collapsed at the match end; the editor must be
        // first responder for Backspace to reach the text view (the find query
        // field owns focus otherwise).
        XCTAssertTrue(window.makeFirstResponder(textView), "editor should become first responder")
        textView.deleteBackward(nil)

        // Only the trailing "c" is deleted — never the whole matched word.
        XCTAssertEqual(textView.string, "pre ab post")
        XCTAssertEqual(textView.selectedRange().length, 0, "caret stays collapsed after delete")
    }

    @MainActor
    func testSettledSearchAndNavigationCompleteWithinBoundOnLargeDocument() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
            "Set MD2_RUN_GUI_TESTS=1 to run this find responsiveness benchmark."
        )

        // ~1 MB document of prose, so a single-letter query yields tens of
        // thousands of matches.
        let sentence = "the quick brown fox jumps over the lazy dog "
        var large = ""
        while large.utf8.count < 1_000_000 {
            large += sentence
        }
        let matchCount = large.utf8.reduce(0) { $1 == UInt8(ascii: "e") ? $0 + 1 : $0 }
        let textView = NSTextView()
        textView.isRichText = false
        textView.string = large
        // Reading `layoutManager` settles the view on TextKit 1, the stack the
        // coordinator paints through, so the counting manager can replace it.
        _ = textView.layoutManager
        let layoutManager = HighlightEditCountingLayoutManager()
        try XCTUnwrap(textView.textContainer).replaceLayoutManager(layoutManager)
        XCTAssertIdentical(textView.layoutManager, layoutManager)
        let coordinator = MarkdownEditorView.Coordinator(
            text: Binding(get: { large }, set: { large = $0 })
        )

        let clock = ContinuousClock()

        // The settled search + highlight update: the cost the debounce now pays
        // once per settled query instead of per keystroke.
        let searchStart = clock.now
        coordinator.updateFind(query: "e", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)
        let searchElapsed = clock.now - searchStart
        let searchSeconds = Self.seconds(searchElapsed)
        XCTAssertLessThan(
            searchSeconds, 5.0,
            "settled search + highlight repaint took \(searchSeconds)s on a ~1 MB document"
        )
        // Positive control: the counter sees the coordinator's painting, so the
        // navigation budget below cannot pass because nothing was counted.
        XCTAssertGreaterThanOrEqual(
            layoutManager.highlightEdits, matchCount,
            "the search should paint all \(matchCount) matches through the counted layout manager"
        )

        // Navigation swaps two pairs of colors in two range edits, one to
        // demote the previous current match and one to promote the new one. That
        // edit count is the incremental property itself, so it holds on any
        // machine; a full repaint makes tens of thousands of edits per step.
        layoutManager.highlightEdits = 0
        let navStart = clock.now
        for _ in 0..<50 {
            coordinator.navigateFind(forward: true, in: textView)
        }
        let navElapsed = clock.now - navStart
        let navSeconds = Self.seconds(navElapsed)
        XCTAssertLessThanOrEqual(
            layoutManager.highlightEdits, 50 * 3,
            "50 find-navigation steps made \(layoutManager.highlightEdits) highlight edits — the per-navigation highlight swap is not incremental"
        )
        // Absolute ceiling that bounds CI time on a regression elsewhere in the
        // step (selection, reveal, reporting); the edit count above is the
        // primary assertion. About 0.7 s on a developer Mac and 1.1 s on a CI
        // runner, so a tight bound here would measure the machine instead.
        XCTAssertLessThan(
            navSeconds, 5.0,
            "50 find-navigation steps took \(navSeconds)s on a ~1 MB document"
        )
    }

    @MainActor
    func testEditingUnderOpenFindBarDoesNotJumpCaretInKeyWindow() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
            "Set MD2_RUN_GUI_TESTS=1 to run this find/edit GUI test."
        )
        _ = NSApplication.shared

        // Matches far apart vertically so a reveal that wrongly ran would scroll.
        var lines = [String]()
        for i in 0..<80 {
            lines.append(i == 0 ? "abc" : i == 60 ? "abc" : "line \(i)")
        }
        var modelText = lines.joined(separator: "\n")
        let coordinator = MarkdownEditorView.Coordinator(
            text: Binding(get: { modelText }, set: { modelText = $0 })
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        // ARC owns the window; the default `true` makes `close()` release it again.
        window.isReleasedWhenClosed = false
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 380, height: 280))
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 380, height: 4000))
        textView.isRichText = false
        textView.string = modelText
        textView.delegate = coordinator
        scrollView.documentView = textView
        window.contentView = scrollView
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        coordinator.observe(scrollView: scrollView)
        coordinator.updateFind(query: "abc", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)
        XCTAssertTrue(window.makeFirstResponder(textView), "editor should become first responder")

        // Caret collapsed at the end of the first match (3); delete the "c".
        textView.setSelectedRange(NSRange(location: 3, length: 0))
        let originBeforeEdit = scrollView.contentView.bounds.origin
        textView.deleteBackward(nil)
        // The coordinator's textDidChange (via the delegate) bumps the find
        // generation. SwiftUI would call updateFind after the edit; drive it.
        coordinator.updateFind(query: "abc", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)

        // The caret stays where the delete left it (2) — not jumped to the next
        // match on line 60.
        XCTAssertEqual(textView.selectedRange().location, 2, "caret must not jump to the next match")
        XCTAssertEqual(textView.selectedRange().length, 0, "caret stays collapsed after delete")

        // A document-edit rebuild suppresses reveal, so the re-index must not
        // scroll. The suppression is synchronous (revealCurrentMatch is skipped),
        // so the clip origin is checked right after the rebuild — no runloop spin.
        let settledOrigin = scrollView.contentView.bounds.origin
        XCTAssertLessThan(
            abs(settledOrigin.y - originBeforeEdit.y), 1.0,
            "a document-edit re-index must not scroll (origin \(settledOrigin) vs \(originBeforeEdit))"
        )
    }

    @MainActor
    func testReturnInQueryFieldDoesNotAdvanceInKeyWindow() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
            "Set MD2_RUN_GUI_TESTS=1 to run this find Return GUI test."
        )
        _ = NSApplication.shared

        var modelText = "abc abc"
        let coordinator = MarkdownEditorView.Coordinator(
            text: Binding(get: { modelText }, set: { modelText = $0 })
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        // ARC owns the window; the default `true` makes `close()` release it again.
        window.isReleasedWhenClosed = false
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 380, height: 280))
        textView.isRichText = false
        textView.string = modelText
        window.contentView = textView
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        coordinator.updateFind(query: "abc", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)
        // Move to the second match.
        coordinator.navigateFind(forward: true, in: textView)
        XCTAssertEqual(textView.selectedRange().location, 7)

        // Return in the query field routes to `.search` (the seam `updateNSView`
        // calls): run the current search now, never advance to the next match.
        coordinator.handleFindNavigation(.search, in: textView)
        coordinator.handleFindNavigation(.search, in: textView)
        XCTAssertEqual(textView.selectedRange().location, 7, "Return must not advance to the next match")
    }

    // Regression: ISSUE-001 — the preview Return routing had no automated guard
    // Found by /qa on 2026-08-20
    // Report: .gstack/qa-reports/qa-report-markdown2-local-2026-08-20.md
    @MainActor
    func testReturnInPreviewQueryFieldIsANoOp() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
            "Set MD2_RUN_GUI_TESTS=1 to run this preview find Return GUI test."
        )
        _ = NSApplication.shared

        // Window-hosted off-screen WKWebView (the Mermaid offscreen pattern) so
        // the preview coordinator's routing runs against a real page environment.
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        let frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        let webView = WKWebView(frame: frame, configuration: configuration)
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = webView
        window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        let coordinator = MarkdownPreviewView.Coordinator()
        var lastReport: (total: Int, index: Int)?
        coordinator.onFindResult = { total, index in lastReport = (total, index) }

        // The routing test only needs the call interface the page exposes, so a
        // stub replaces the production find script (injected by the real load
        // path) with the same contract: `__md2Find` resets the current match to
        // 1 when re-run, `__md2FindNext` advances the index.
        let stubInstalled = expectation(description: "find stub installed")
        var stubError: Error?
        webView.evaluateJavaScript("""
            window.__md2FindState = { current: 1, total: 3 };
            window.__md2FindRuns = 0;
            window.__md2Find = function (query) {
                window.__md2FindRuns += 1;
                window.__md2FindState.current = 0;
                return { total: 3, index: 1 };
            };
            window.__md2FindNext = function (forward) {
                window.__md2FindState.current =
                    ((window.__md2FindState.current + (forward ? 1 : -1)) % 3 + 3) % 3;
                return { total: 3, index: window.__md2FindState.current + 1 };
            };
            true;
        """) { _, error in
            stubError = error
            stubInstalled.fulfill()
        }
        wait(for: [stubInstalled], timeout: 10)
        XCTAssertNil(stubError, "stub install must not fail")

        func evaluate(_ script: String) throws -> String? {
            let done = expectation(description: "evaluate: \(script.prefix(40))")
            var value: Any?
            var error: Error?
            webView.evaluateJavaScript(script) { result, jsError in
                value = result
                error = jsError
                done.fulfill()
            }
            wait(for: [done], timeout: 10)
            if let error { throw error }
            return value as? String
        }

        // Two Returns in the query field must do nothing: no search re-run (the
        // production script would reset to match 1 and scroll), no navigation.
        coordinator.handleFindNavigation(.search, in: webView)
        coordinator.handleFindNavigation(.search, in: webView)
        let stateAfterReturn = try XCTUnwrap(
            evaluate("JSON.stringify(window.__md2FindState) + '|' + window.__md2FindRuns"),
            "stub state must be readable"
        )
        XCTAssertEqual(
            stateAfterReturn,
            "{\"current\":1,\"total\":3}|0",
            "Return must not re-run the search or advance on the preview"
        )

        // Find Next still navigates through the same seam.
        coordinator.handleFindNavigation(.next, in: webView)
        let stateAfterNext = try XCTUnwrap(
            evaluate("JSON.stringify(window.__md2FindState)"),
            "stub state must be readable"
        )
        XCTAssertEqual(stateAfterNext, "{\"current\":2,\"total\":3}", "Find Next still advances on the preview")
        XCTAssertEqual(lastReport?.index, 3, "navigation reports the new position")
        XCTAssertEqual(lastReport?.total, 3)
    }

    private static func seconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

private extension NSLayoutManager {
    func hasTemporaryColor(at index: Int) -> Bool {
        let attrs = temporaryAttributes(atCharacterIndex: index, effectiveRange: nil)
        return attrs[.foregroundColor] != nil || attrs[.backgroundColor] != nil
    }
}

/// Counts the temporary-attribute edits find highlighting makes, so a test can
/// assert how much a step repaints without timing it.
private final class HighlightEditCountingLayoutManager: NSLayoutManager {
    var highlightEdits = 0

    override func addTemporaryAttributes(
        _ attrs: [NSAttributedString.Key: Any],
        forCharacterRange charRange: NSRange
    ) {
        highlightEdits += 1
        super.addTemporaryAttributes(attrs, forCharacterRange: charRange)
    }

    override func addTemporaryAttribute(
        _ attrName: NSAttributedString.Key,
        value: Any,
        forCharacterRange charRange: NSRange
    ) {
        highlightEdits += 1
        super.addTemporaryAttribute(attrName, value: value, forCharacterRange: charRange)
    }

    override func removeTemporaryAttribute(
        _ attrName: NSAttributedString.Key,
        forCharacterRange charRange: NSRange
    ) {
        highlightEdits += 1
        super.removeTemporaryAttribute(attrName, forCharacterRange: charRange)
    }
}
