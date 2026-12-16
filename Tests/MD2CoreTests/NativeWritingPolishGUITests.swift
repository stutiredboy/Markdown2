import AppKit
import Combine
import PDFKit
import SwiftUI
import WebKit
import XCTest
@testable import MD2App

final class NativeWritingPolishGUITests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
                          "Set MD2_RUN_GUI_TESTS=1 to run native writing GUI tests.")
    }

    @MainActor
    func testChangingTypewriterScrollingKeepsNativeFindEditingAtNarrowWidths() throws {
        for language in [AppLanguage.english, .zhHans] {
            let harness = InteractionTestWindow()
            defer { harness.close() }
            harness.settings.language = language
            harness.store.text = Self.markdown
            harness.host(ContentView(document: harness.store, settings: harness.settings, onOpen: {}),
                         width: DocumentLayoutMetrics.minimumWindowWidth(mode: .split))

            for mode in [EditorMode.write, .split, .read] {
                try switchMode(to: mode, in: harness)
                if mode == .split {
                    let split = try XCTUnwrap(harness.descendants(NSSplitView.self).first)
                    split.setPosition(DocumentLayoutMetrics.splitEditorMinWidth, ofDividerAt: 0)
                    harness.spin()
                }
                if let editor = harness.store.editorSession.textView, mode != .read {
                    XCTAssertTrue(harness.window.makeFirstResponder(editor))
                }
                harness.store.requestFind(.showReplace)
                let pane: SplitPane = mode == .read ? .preview : .editor
                harness.spin(until: { NativeFindFocus.pane(in: harness.window) == pane })
                XCTAssertEqual(NativeFindFocus.pane(in: harness.window), pane)
                try harness.enterQuery("needle")
                let query = try XCTUnwrap(harness.queryField)
                let fields: [(NSTextField, String)]
                if mode == .read {
                    let web = try XCTUnwrap(activePreview(in: harness))
                    try harness.waitForPage(
                        "\(PreviewFindRanges.count) === 2",
                        in: web,
                        context: "Read Find results have settled before changing the setting"
                    )
                    fields = [(query, "needle")]
                } else {
                    let source = try XCTUnwrap(harness.store.editorSession.textView)
                    let firstMatch = (source.string as NSString).range(of: "needle")
                    harness.spin(until: { source.selectedRange().location == NSMaxRange(firstMatch) })
                    XCTAssertEqual(source.selectedRange().location, NSMaxRange(firstMatch))
                    let replacement = try XCTUnwrap(harness.descendants(NSTextField.self).first {
                        $0.placeholderString == harness.settings.text(.replaceWith)
                    })
                    XCTAssertTrue(harness.window.makeFirstResponder(replacement))
                    try XCTUnwrap(replacement.currentEditor()).insertText("修订")
                    fields = [(query, "needle"), (replacement, "修订")]
                }
                for (field, value) in fields {
                    XCTAssertTrue(harness.window.makeFirstResponder(field))
                    let fieldEditor = try XCTUnwrap(field.currentEditor())
                    let selected = NSRange(location: 0, length: 1)
                    fieldEditor.selectedRange = selected
                    harness.spin()
                    let source = harness.store.editorSession.textView
                    let sourceSelection = source?.selectedRange()
                    let sourceScroll = mode == .read ? nil : try XCTUnwrap(source?.enclosingScrollView)
                    if let sourceScroll {
                        // An offset away from the caret exposes an unsolicited
                        // recenter. Measure the origin independently of the
                        // Find bar's animated height and search-status layout.
                        sourceScroll.contentView.scroll(to: NSPoint(x: 0, y: 320))
                        sourceScroll.reflectScrolledClipView(sourceScroll.contentView)
                        harness.spin()
                    }
                    let sourceOffset = sourceScroll?.contentView.bounds.minY
                    if let sourceOffset { XCTAssertGreaterThan(sourceOffset, 250) }
                    let preview = activePreview(in: harness)
                    XCTAssertEqual(preview != nil, mode != .write)
                    let previewOffset = try preview.map { web in
                        if mode == .split {
                            return try settledPreviewScroll(in: harness, web: web)
                        }
                        return try XCTUnwrap(harness.js("scrollY", web) as? Double)
                    }
                    for enabled in [true, false] {
                        harness.settings.usesTypewriterScrolling = enabled
                        harness.spin()
                        let context = "\(language.rawValue) / \(mode) / \(value) / \(enabled)"
                        XCTAssertTrue(harness.window.firstResponder === fieldEditor, context)
                        XCTAssertTrue(field.currentEditor() === fieldEditor, context)
                        XCTAssertEqual(NativeFindFocus.pane(in: harness.window), pane, context)
                        XCTAssertEqual(fieldEditor.string, value, context)
                        XCTAssertEqual(fieldEditor.selectedRange, selected, context)
                        XCTAssertEqual(source?.selectedRange(), sourceSelection, context)
                        if let sourceScroll, let sourceOffset {
                            XCTAssertTrue(source?.enclosingScrollView === sourceScroll, context)
                            XCTAssertEqual(sourceScroll.contentView.bounds.minY, sourceOffset, accuracy: 1, context)
                        }
                        XCTAssertTrue(activePreview(in: harness) === preview, context)
                        XCTAssertEqual(try preview.map { try XCTUnwrap(harness.js("scrollY", $0) as? Double) },
                                       previewOffset, context)
                    }
                }
                try harness.press(.closeFind)
            }
        }
    }

    @MainActor
    private func settledPreviewScroll(in harness: InteractionTestWindow, web: WKWebView) throws -> Double {
        // The preceding source scroll asynchronously drives the preview. Take
        // the baseline after that follow has settled, before toggling typewriter.
        let deadline = ContinuousClock.now + .seconds(5)
        let coordinator = try XCTUnwrap(web.navigationDelegate as? MarkdownPreviewView.Coordinator)
        let navigation = try XCTUnwrap(coordinator.documentLoader.currentNavigation)
        let page = try XCTUnwrap(web.url)
        var reply: Result<Any, Error>?
        func sameHost() -> Bool {
            web.window === harness.window && web.navigationDelegate === coordinator && web.url == page
                && coordinator.documentLoader.currentNavigation === navigation && coordinator.viewportIsReady
                && !coordinator.hasContentInFlight
        }
        // Observe one sample per rendered frame in WebKit. Native JavaScript
        // round trips can race the frames that apply source-to-preview follows.
        web.callAsyncJavaScript("""
            if (location.href !== page) return null;
            return await new Promise(resolve => {
                const doc = document;
                let previous, stableSince;
                let frameID, timeoutID;
                const changed = () => { previous = undefined; };
                const finish = value => {
                    cancelAnimationFrame(frameID);
                    clearTimeout(timeoutID);
                    removeEventListener('scroll', changed);
                    resolve(value);
                };
                const frame = now => {
                    if (document !== doc || location.href !== page) { finish(null); return; }
                    const offset = scrollY;
                    if (offset !== previous) { previous = offset; stableSince = now; }
                    if (now - stableSince >= 350) { finish(offset); return; }
                    frameID = requestAnimationFrame(frame);
                };
                addEventListener('scroll', changed, {passive: true});
                timeoutID = setTimeout(() => finish(null), 5000);
                frameID = requestAnimationFrame(frame);
            });
            """, arguments: ["page": page.absoluteString], in: nil, in: .page) { reply = $0 }
        harness.spin(until: { ContinuousClock.now >= deadline || !sameHost() || reply != nil })
        guard ContinuousClock.now < deadline, sameHost(), case let .success(value)? = reply,
              let offset = value as? Double, offset.isFinite else {
            return try XCTUnwrap(nil as Double?, "the split preview never settled after scrolling the source "
                + "MD2_SPLIT_SETTLE completed=\(reply != nil) sameHost=\(sameHost()) "
                + "loading=\(web.isLoading) visible=\(harness.window.isVisible) key=\(harness.window.isKeyWindow)")
        }
        return offset
    }

    @MainActor
    func testModesKeepWorkingSelectionAndDoNotRevealHiddenFindUntilExplicitNavigation() throws {
        let foreground = try ForegroundTestWindow()
        defer { foreground.restore() }
        let harness = InteractionTestWindow()
        defer { harness.close() }
        harness.settings.usesTypewriterScrolling = true
        harness.store.text = Self.markdown
        harness.host(ContentView(document: harness.store, settings: harness.settings, onOpen: {}), orderKey: false)
        let editor = try XCTUnwrap(harness.store.editorSession.textView)
        try foreground.prepare(harness.window, target: editor)
        let nativeSource = editor.string as NSString
        let workingSelection = nativeSource.range(of: "🧭 修订位置")
        let firstMatch = nativeSource.range(of: "needle")
        let lastMatch = nativeSource.range(of: "needle", options: .backwards)
        XCTAssertNotEqual(workingSelection.location, NSNotFound)
        XCTAssertNotEqual(firstMatch, lastMatch)

        harness.store.requestFind(.show)
        harness.spin(until: { harness.queryField?.currentEditor() != nil })
        try harness.enterQuery("needle")
        harness.spin(until: { editor.selectedRange().location == NSMaxRange(firstMatch) })
        XCTAssertEqual(editor.selectedRange().location, NSMaxRange(firstMatch))
        try harness.press(.closeFind)

        XCTAssertTrue(harness.window.makeFirstResponder(editor))
        editor.setSelectedRange(workingSelection)
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        let workingRect = harness.targetRect(workingSelection, in: editor)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: workingRect.minY - 20))
        scroll.reflectScrolledClipView(scroll.contentView)
        harness.spin()
        XCTAssertTrue(editor.visibleRect.intersects(harness.targetRect(workingSelection, in: editor)))
        XCTAssertGreaterThan(editor.visibleRect.minY, 500)
        let originalOffset = editor.visibleRect.minY
        try switchMode(to: .read, in: harness)
        try waitForHiddenPreviewQuery(in: harness)
        var deliveredAnchors: [String] = []
        let anchorObservation = harness.store.$editorJumpAnchor.compactMap { $0 }.sink {
            deliveredAnchors.append(String(describing: $0))
        }
        try switchMode(to: .write, in: harness)
        // SwiftUI can mount the editor before its viewport anchor has settled.
        // Wait for the exact restored offset before the next mode captures it.
        harness.spin(until: { abs(editor.visibleRect.minY - originalOffset) <= 1 })
        anchorObservation.cancel()
        XCTAssertEqual(editor.visibleRect.minY, originalOffset, accuracy: 1,
                       "a passive same-width round trip must restore the wrapped editor viewport. Delivered: \(deliveredAnchors)")
        XCTAssertEqual(editor.selectedRange(), workingSelection)

        for mode in [EditorMode.split, .read, .write] {
            try switchMode(to: mode, in: harness)
            XCTAssertEqual(editor.selectedRange(), workingSelection, "\(mode) displaced the working selection")
            if mode != .read {
                XCTAssertTrue(harness.store.editorSession.textView === editor)
                try harness.waitForTarget(workingSelection, in: editor,
                                          context: "\(mode) keeps the working line visible")
            }
            XCTAssertNil(harness.queryField)
        }

        try switchMode(to: .read, in: harness)
        try waitForHiddenPreviewQuery(in: harness, requiresForeground: true)
        let web = try XCTUnwrap(activePreview(in: harness))
        let preview = try XCTUnwrap(web.navigationDelegate as? MarkdownPreviewView.Coordinator)
        let destination = nativeSource.range(of: "Ordinary draft paragraph 72.")
        XCTAssertNotEqual(destination.location, NSNotFound)
        let targetLine = try XCTUnwrap(destination.location == NSNotFound ? nil
            : nativeSource.substring(to: destination.location).components(separatedBy: "\n").count)
        var route: [(line: Int?, editorPosition: Bool)] = []
        let readObservation = harness.store.$editorJumpAnchor.dropFirst().compactMap { $0 }.sink {
            route.append(($0.targetSourceLine, $0.editorPosition != nil))
        }
        defer { readObservation.cancel() }
        let scrollDetails = try harness.js("""
            (() => {
                const target = Array.from(document.querySelectorAll('main > p')).find(
                    paragraph => paragraph.textContent === 'Ordinary draft paragraph 72.');
                if (!target) return null;
                const before = scrollY;
                const band = Math.min(64, innerHeight * 0.25);
                const requested = target.getBoundingClientRect().top + scrollY - band + 4;
                scrollTo(0, requested);
                const anchor = window.__md2CaptureAnchor?.();
                return {positions: [before, requested, scrollY], anchorAvailable: !!anchor,
                    movedFromAnchor: anchor?.movedFromAnchor === true,
                    capturedTarget: anchor?.line === Number(target.getAttribute('data-md2-source-line'))};
            })()
            """, web) as? [String: Any]
        // Request the mode change before a debounced scroll report can replace
        // the live capture. The observed page anchor is only test evidence.
        try switchMode(to: .write, in: harness)
        let previewScroll = scrollDetails?["positions"] as? [Double]
        let scrollWitness = previewScroll?.count == 3 ? previewScroll : nil
        XCTAssertTrue(scrollWitness.map { $0[2] > $0[0] + 300 } == true)
        XCTAssertEqual(scrollDetails?["capturedTarget"] as? Bool, true)
        XCTAssertEqual(scrollDetails?["movedFromAnchor"] as? Bool, true)
        XCTAssertEqual(preview.modeCaptureOutcome, .moved)
        XCTAssertTrue(route.contains { $0.line == targetLine }, "Read mode must publish the captured target line")
        do {
            try harness.waitForTarget(destination, in: editor,
                                      context: "Read navigation must take precedence over the passive source bookmark")
        } catch {
            print("MD2_READ_NAVIGATION observations=\(route.count) matchedTarget=\(route.contains { $0.line == targetLine }) "
                  + "anchorLines=\(route.map { $0.line ?? -1 }) nativePositions=\(route.map { $0.editorPosition }) "
                  + "previewScrollBeforeRequestedObserved=\(scrollWitness ?? []) "
                  + "anchorAvailable=\(scrollDetails?["anchorAvailable"] as? Bool == true) "
                  + "movedFromAnchor=\(scrollDetails?["movedFromAnchor"] as? Bool == true) "
                  + "capturedTarget=\(scrollDetails?["capturedTarget"] as? Bool == true) "
                  + "modeCapture=\(preview.modeCaptureOutcome.rawValue)")
            throw error
        }
        readObservation.cancel()
        XCTAssertEqual(editor.selectedRange(), workingSelection,
                       "Read navigation changes the viewport while retaining the source selection")
        XCTAssertTrue(harness.window.firstResponder === editor)
        XCTAssertEqual(harness.store.text, Self.markdown)
        XCTAssertFalse(harness.store.undoManager.canUndo)

        harness.store.requestFind(.next)
        harness.spin(until: { [NSMaxRange(firstMatch), NSMaxRange(lastMatch)].contains(editor.selectedRange().location) })
        XCTAssertTrue([NSMaxRange(firstMatch), NSMaxRange(lastMatch)].contains(editor.selectedRange().location),
                      "explicit Find Next must still use the retained query")
    }

    @MainActor
    func testTypewriterPreferencePreservesSourceBytesAndHTMLAndPDFExport() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Writing.md")
        let html = directory.appendingPathComponent("Writing.html")
        let pdf = directory.appendingPathComponent("Writing.pdf")
        let bytes = Data("# Writing / 写作\r\n\r\nA **working draft** with bilingual prose. 中文例句。\r\n".utf8)
        try bytes.write(to: source)
        let store = DocumentStore(pdfDestinationPicker: { _ in pdf }, htmlDestinationPicker: { _ in html })
        store.open(source)
        defer { _ = store.closeDocument(discardRecovery: false) }
        let harness = InteractionTestWindow(store: store)
        defer { harness.close() }
        harness.host(ContentView(document: store, settings: harness.settings, onOpen: {}))
        let editor = try XCTUnwrap(store.editorSession.textView)
        let original = try export(store, html: html, pdf: pdf, in: harness)
        try FileManager.default.removeItem(at: pdf)
        try FileManager.default.removeItem(at: html)

        harness.settings.usesTypewriterScrolling = true
        harness.spin()
        let enabled = try export(store, html: html, pdf: pdf, in: harness)
        XCTAssertEqual(enabled.html, original.html)
        XCTAssertEqual(enabled.pdfText, original.pdfText)
        XCTAssertEqual(enabled.pdfPages, original.pdfPages)
        XCTAssertFalse(store.isDirty)
        XCTAssertFalse(store.undoManager.canUndo)
        XCTAssertEqual(Data(editor.string.utf8), bytes)
        XCTAssertTrue(store.save())
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    @MainActor
    private func switchMode(to mode: EditorMode, in harness: InteractionTestWindow) throws {
        let outgoing = activePreview(in: harness)
        harness.store.requestMode(mode)
        func mounted() -> Bool {
            let source = harness.store.editorSession.textView?.window === harness.window
            guard source == (mode != .read) else { return false }
            if mode == .write { return activePreview(in: harness) == nil }
            return activePreview(in: harness, excluding: outgoing) != nil
        }
        harness.spin(until: mounted, timeout: 10)
        XCTAssertTrue(mounted(), "surfaces for \(mode) did not mount")
        if mode != .write {
            let web = try XCTUnwrap(activePreview(in: harness, excluding: outgoing))
            try harness.waitForPage("document.querySelector('main')?.textContent.includes('修订位置')",
                                    in: web, context: "\(mode) preview loaded")
        }
        harness.spin()
    }

    @MainActor
    private func activePreview(in harness: InteractionTestWindow, excluding outgoing: WKWebView? = nil) -> WKWebView? {
        // SwiftUI can keep the old WebKit view in the hierarchy while the
        // destination mounts. The old page can still answer JavaScript.
        harness.descendants(WKWebView.self).first {
            $0 !== outgoing && $0.window === harness.window
                && ($0.navigationDelegate as? MarkdownPreviewView.Coordinator)?.resourceContextIsActive == true
        }
    }

    @MainActor
    private func waitForHiddenPreviewQuery(in harness: InteractionTestWindow, requiresForeground: Bool = false) throws {
        let web = try XCTUnwrap(activePreview(in: harness))
        let coordinator = try XCTUnwrap(web.navigationDelegate as? MarkdownPreviewView.Coordinator)
        let navigation = coordinator.documentLoader.currentNavigation
        let page = coordinator.documentLoader.documentPageURL
        let foregroundReady: (() throws -> Bool)? = requiresForeground ? {
            InteractionTestWindow.deliverWindowEvents()
            _ = try XCTUnwrap(self.activePreview(in: harness) === web && web.navigationDelegate === coordinator
                && navigation != nil && coordinator.documentLoader.currentNavigation === navigation
                && page != nil && coordinator.documentLoader.documentPageURL == page ? web : nil,
                "The hidden Find query lost its original Read page")
            return ForegroundTestWindow.isReady(harness.window, target: web) && web.url == page
                && coordinator.viewportIsReady && !coordinator.hasContentInFlight
        } : nil
        XCTAssertNil(coordinator.onOutlineMarginChange, "a document without headings does not measure room for an outline")
        try harness.waitForPage(
            """
            (() => {
                const working = Array.from(document.querySelectorAll('main > p')).find(
                    paragraph => paragraph.textContent.includes('修订位置'));
                if (!working) return false;
                const rect = working.getBoundingClientRect();
                return \(PreviewFindRanges.count) === 2
                    && scrollY > 500 && rect.bottom > 0 && rect.top < innerHeight;
            })()
            """,
            in: web, context: "a hidden Find query must build its matches without displacing the preview anchor",
            fixtureReady: foregroundReady
        )
    }

    @MainActor
    private func export(_ store: DocumentStore, html: URL, pdf: URL, in harness: InteractionTestWindow) throws
        -> (html: Data, pdfText: String, pdfPages: Int) {
        let finished = expectation(description: "Started HTML and PDF export")
        Task {
            await store.exportHTML()
            await store.exportPDF()
            finished.fulfill()
        }
        wait(for: [finished], timeout: 15)
        harness.spin(until: { FileManager.default.fileExists(atPath: pdf.path) || store.alert != nil }, timeout: 35)
        XCTAssertNil(store.alert)
        let pageData = try Data(contentsOf: html)
        XCTAssertTrue(String(decoding: pageData, as: UTF8.self).contains("<strong>working draft</strong>"))
        let pdfDocument = try XCTUnwrap(PDFDocument(url: pdf))
        let pdfText = try XCTUnwrap(pdfDocument.string)
        XCTAssertTrue(pdfText.contains("working draft"))
        return (pageData, pdfText, pdfDocument.pageCount)
    }

    private static let markdown = (1...90).map { line in
        switch line {
        case 1, 90: "A needle on line \(line)."
        case 46: String(repeating: "The notes record the reasoning behind each change. ", count: 10)
            + "Keep the bilingual phrase 🧭 修订位置 selected while reviewing this section."
        default: "Ordinary draft paragraph \(line)."
        }
    }.joined(separator: "\n\n")
}
