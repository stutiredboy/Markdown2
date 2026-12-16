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
            let foreground = try ForegroundTestWindow()
            defer { foreground.restore() }
            let harness = InteractionTestWindow()
            defer { harness.close() }
            harness.settings.language = language
            harness.store.text = Self.markdown
            harness.host(ContentView(document: harness.store, settings: harness.settings, onOpen: {}),
                         width: DocumentLayoutMetrics.minimumWindowWidth(mode: .split), orderKey: false)
            let editor = try XCTUnwrap(harness.store.editorSession.textView)
            try foreground.prepare(harness.window, target: editor)

            for mode in [EditorMode.write, .split, .read] {
                let preview = try switchMode(to: mode, in: harness) {
                    if mode == .split {
                        let split = try XCTUnwrap(harness.descendants(NSSplitView.self).first)
                        split.setPosition(DocumentLayoutMetrics.splitEditorMinWidth, ofDividerAt: 0)
                        harness.spin()
                    }
                }
                try preview?.requireReady(.find)
                if let editor = harness.store.editorSession.textView, mode != .read {
                    XCTAssertTrue(harness.window.makeFirstResponder(editor))
                }
                harness.store.requestFind(.showReplace)
                let pane: SplitPane = mode == .read ? .preview : .editor
                harness.spin(until: { NativeFindFocus.pane(in: harness.window) == pane })
                XCTAssertEqual(NativeFindFocus.pane(in: harness.window), pane)
                try preview?.requireReady(.find)
                try harness.enterQuery("needle")
                let query = try XCTUnwrap(harness.queryField)
                let findOwner = try XCTUnwrap(harness.findOwner(of: query))
                let findRoot = try XCTUnwrap(harness.window.contentView)
                let fields: [(NSTextField, String)]
                if mode == .read {
                    let read = try XCTUnwrap(preview)
                    _ = try read.request(.find, until: .now + .seconds(5), script: """
                        return await observe(() => \(PreviewFindRanges.count) === 2 ? true : null);
                        """)
                    fields = [(query, "needle")]
                } else {
                    let source = try XCTUnwrap(harness.store.editorSession.textView)
                    let firstMatch = (source.string as NSString).range(of: "needle")
                    harness.spin(until: { source.selectedRange().location == NSMaxRange(firstMatch) })
                    XCTAssertEqual(source.selectedRange().location, NSMaxRange(firstMatch))
                    let replacement = try XCTUnwrap(harness.descendants(NSTextField.self).first {
                        $0.placeholderString == harness.settings.text(.replaceWith)
                    })
                    try preview?.requireReady(.find)
                    XCTAssertTrue(harness.window.makeFirstResponder(replacement))
                    try XCTUnwrap(replacement.currentEditor()).insertText("修订")
                    fields = [(query, "needle"), (replacement, "修订")]
                }
                for (field, value) in fields {
                    try preview?.requireReady(.find)
                    XCTAssertTrue(harness.window.makeFirstResponder(field))
                    let fieldEditor = try XCTUnwrap(field.currentEditor())
                    let selected = NSRange(location: 0, length: 1)
                    fieldEditor.selectedRange = selected
                    harness.spin()
                    let source = harness.store.editorSession.textView
                    let sourceSelection = source?.selectedRange()
                    let sourceScroll = mode == .read ? nil : try XCTUnwrap(source?.enclosingScrollView)
                    let settleDeadline = ContinuousClock.now + .seconds(5)
                    if let sourceScroll {
                        if let preview {
                            _ = try preview.request(.splitSettle, until: settleDeadline, script: "return true;")
                        }
                        // An offset away from the caret exposes an unsolicited
                        // recenter. Measure the origin independently of the
                        // Find bar's animated height and search-status layout.
                        sourceScroll.contentView.scroll(to: NSPoint(x: 0, y: 320))
                        sourceScroll.reflectScrolledClipView(sourceScroll.contentView)
                        harness.spin()
                    }
                    let sourceOffset = sourceScroll?.contentView.bounds.minY
                    if let sourceOffset { XCTAssertGreaterThan(sourceOffset, 250) }
                    XCTAssertEqual(preview != nil, mode != .write)
                    let previewOffset = try preview.map {
                        try mode == .split ? settledPreviewScroll(in: $0, until: settleDeadline) : previewScroll(in: $0)
                    }
                    for enabled in [true, false] {
                        try preview?.requireReady(.offset)
                        harness.settings.usesTypewriterScrolling = enabled
                        harness.spin()
                        let context = "\(language.rawValue)/\(mode) replacement=\(field !== query) enabled=\(enabled)"
                        XCTAssertTrue(harness.window.firstResponder === fieldEditor, context)
                        XCTAssertTrue(field.currentEditor() === fieldEditor, context)
                        XCTAssertEqual(NativeFindFocus.pane(in: harness.window), pane, context)
                        XCTAssertTrue(fieldEditor.string.utf16.elementsEqual(value.utf16), context)
                        XCTAssertEqual(fieldEditor.selectedRange, selected, context)
                        XCTAssertTrue(harness.store.editorSession.textView === editor, context)
                        XCTAssertEqual(source?.selectedRange(), sourceSelection, context)
                        if let sourceScroll, let sourceOffset {
                            XCTAssertTrue(source?.enclosingScrollView === sourceScroll, context)
                            XCTAssertEqual(sourceScroll.contentView.bounds.minY, sourceOffset, accuracy: 1, context)
                        }
                        XCTAssertTrue(activePreview(in: harness) === preview?.web, context)
                        XCTAssertTrue(try preview.map { try previewScroll(in: $0) } == previewOffset, context)
                    }
                }
                try preview?.requireReady(.find)
                let focusTarget = try XCTUnwrap(pane == .editor ? editor as NSView? : preview?.web as NSView?)
                try harness.closeNarrowFind(query: query, lastField: try XCTUnwrap(fields.last?.0), owner: findOwner,
                                            root: findRoot, pane: pane, focusTarget: focusTarget,
                                            mode: mode, language: language)
            }
        }
    }

    @MainActor
    private func settledPreviewScroll(in preview: PreviewInteraction, until deadline: ContinuousClock.Instant) throws -> Double {
        let result = try preview.request(.splitSettle, until: deadline, early: true, script: """
            \(PreviewInteraction.scrollStability)
            const stability = stableScroll();
            return await observe(now => stability.sample(now, scrollY), stability.reset);
            """)
        return try XCTUnwrap((result as? Double).flatMap { $0.isFinite ? $0 : nil })
    }

    @MainActor
    private func previewScroll(in preview: PreviewInteraction) throws -> Double {
        let result = try preview.request(.offset, until: .now + .seconds(5), script: "return scrollY;")
        return try XCTUnwrap((result as? Double).flatMap { $0.isFinite ? $0 : nil })
    }

    @MainActor
    func testModesKeepWorkingSelectionAndDoNotRevealHiddenFindUntilExplicitNavigation() throws {
        let foreground = try ForegroundTestWindow()
        defer { foreground.restore() }
        let harness = InteractionTestWindow()
        defer { harness.close(retainMountedPreview: true) }
        var modeSequence = 0
        @MainActor func switchReadingMode(to mode: EditorMode) throws -> PreviewInteraction? {
            modeSequence += 1
            return try switchMode(to: mode, in: harness, mountSequence: modeSequence)
        }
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
        let passive = try XCTUnwrap(try switchReadingMode(to: .read))
        try waitForHiddenPreviewQuery(in: passive)
        var deliveredAnchors = 0
        let anchorObservation = harness.store.$editorJumpAnchor.compactMap { $0 }.sink { _ in
            deliveredAnchors += 1
        }
        _ = try switchReadingMode(to: .write)
        // SwiftUI can mount the editor before its viewport anchor has settled.
        // Wait for the exact restored offset before the next mode captures it.
        harness.spin(until: { abs(editor.visibleRect.minY - originalOffset) <= 1 })
        anchorObservation.cancel()
        XCTAssertEqual(editor.visibleRect.minY, originalOffset, accuracy: 1,
                       "a passive same-width round trip must restore the wrapped editor viewport. Delivered: \(deliveredAnchors)")
        XCTAssertEqual(editor.selectedRange(), workingSelection)

        for mode in [EditorMode.split, .read, .write] {
            _ = try switchReadingMode(to: mode)
            XCTAssertEqual(editor.selectedRange(), workingSelection, "\(mode) displaced the working selection")
            if mode != .read {
                XCTAssertTrue(harness.store.editorSession.textView === editor)
                try harness.waitForTarget(workingSelection, in: editor,
                                          context: "\(mode) keeps the working line visible")
            }
            XCTAssertNil(harness.queryField)
        }

        let read = try XCTUnwrap(try switchReadingMode(to: .read))
        let destination = nativeSource.range(of: "Ordinary draft paragraph 72.")
        XCTAssertNotEqual(destination.location, NSNotFound)
        let targetLine = try XCTUnwrap(destination.location == NSNotFound ? nil
            : nativeSource.substring(to: destination.location).components(separatedBy: "\n").count)
        try waitForHiddenPreviewQuery(in: read, requiresDestination: true)
        var route: [(line: Int?, elapsed: Duration?)] = []
        var requested: ContinuousClock.Instant?
        let readObservation = harness.store.$editorJumpAnchor.dropFirst().compactMap { $0 }.sink {
            route.append(($0.targetSourceLine, requested.map { $0.duration(to: .now) }))
        }
        defer { readObservation.cancel() }
        let witness = try read.request(.readScroll, until: .now + .seconds(5), script: """
            const target = window.__md2InteractionPage.readDestination;
            if (!target?.isConnected || target !== document.querySelector('[data-md2-source-line="\(targetLine)"]'))
                throw Error();
            const before = scrollY;
            const band = Math.min(64, innerHeight * 0.25);
            scrollTo(0, target.getBoundingClientRect().top + scrollY - band + 4);
            const anchor = window.__md2CaptureAnchor?.();
            return [scrollY > before + 300, anchor?.line === \(targetLine), anchor?.movedFromAnchor === true];
            """)
        _ = try XCTUnwrap((witness as? [Bool]) == [true, true, true] ? true : nil,
                           "Read scroll must move, find the target and report movement from the anchor")
        // The page witness is evidence only. Request the product's separate
        // single capture immediately, then await the original editor mount.
        requested = .now
        harness.store.requestMode(.write)
        try waitForMode(.write, in: harness, excluding: read.web)
        let matched = route.contains { $0.line == targetLine }
        let elapsed = route.last?.elapsed?.components
        let milliseconds = elapsed.map { $0.seconds * 1000 + $0.attoseconds / 1_000_000_000_000_000 }
        print("MD2_READ_NAVIGATION modeCapture=\(read.coordinator.modeCaptureOutcome.rawValue) "
              + "publications=\(route.count) matchedTarget=\(matched) ms=\(milliseconds ?? -1)")
        XCTAssertEqual(read.coordinator.modeCaptureOutcome, .moved)
        XCTAssertEqual(route.count, 1, "Read mode must publish one captured anchor")
        XCTAssertTrue(matched, "Read mode must publish the captured target line")
        XCTAssertTrue(harness.store.editorSession.textView === editor)
        try harness.waitForTarget(destination, in: editor,
                                  context: "Read navigation must take precedence over the passive source bookmark")
        InteractionTestWindow.deliverWindowEvents()
        XCTAssertTrue(ForegroundTestWindow.isReady(harness.window, target: editor))
        readObservation.cancel()
        XCTAssertEqual(editor.selectedRange(), workingSelection,
                       "Read navigation changes the viewport while retaining the source selection")
        XCTAssertTrue(harness.window.firstResponder === editor)
        XCTAssertTrue(harness.store.text.utf16.elementsEqual(Self.markdown.utf16))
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

    @discardableResult
    @MainActor
    private func switchMode(to mode: EditorMode, in harness: InteractionTestWindow,
                            mountSequence: Int? = nil,
                            layout: () throws -> Void = {}) throws -> PreviewInteraction? {
        let outgoing = activePreview(in: harness)
        InteractionTestWindow.deliverWindowEvents()
        let target = try XCTUnwrap(outgoing as NSView? ?? harness.store.editorSession.textView)
        _ = try XCTUnwrap(ForegroundTestWindow.isReady(harness.window, target: target) ? true : nil,
                          "mode request lost the foreground fixture")
        harness.store.requestMode(mode)
        try waitForMode(mode, in: harness, excluding: outgoing)
        try layout()
        guard mode != .write else { return nil }
        let web = try XCTUnwrap(activePreview(in: harness, excluding: outgoing))
        let deadline = ContinuousClock.now + .seconds(5)
        if let mountSequence {
            return try PreviewInteraction(web: web, window: harness.window, deadline: deadline,
                                          mount: (mode, mountSequence, "修订位置"))
        }
        let page = try PreviewInteraction(web: web, window: harness.window, deadline: deadline)
        _ = try page.request(.mount, until: deadline, script: """
            return await observe(() => document.querySelector('main')?.textContent.includes('修订位置') ? true : null);
            """)
        return page
    }

    @MainActor
    private func waitForMode(_ mode: EditorMode, in harness: InteractionTestWindow, excluding outgoing: WKWebView?) throws {
        func mounted() -> Bool {
            let source = harness.store.editorSession.textView?.window === harness.window
            guard source == (mode != .read) else { return false }
            if mode == .write { return activePreview(in: harness) == nil }
            return activePreview(in: harness, excluding: outgoing) != nil
        }
        let deadline = ContinuousClock.now + .seconds(10)
        repeat {
            InteractionTestWindow.deliverWindowEvents()
            guard NSApp.isActive, harness.window.isKeyWindow, NSApp.keyWindow === harness.window else {
                _ = try XCTUnwrap(nil as Bool?, "mode transition lost the original foreground window")
                return
            }
            let target = mode == .read ? activePreview(in: harness, excluding: outgoing) as NSView?
                : harness.store.editorSession.textView
            if mounted(), let target, ForegroundTestWindow.isReady(harness.window, target: target), .now < deadline {
                return
            }
            PreviewInteraction.yield()
        } while .now < deadline
        _ = try XCTUnwrap(nil as Bool?, "mode did not mount in the foreground fixture")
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
    private func waitForHiddenPreviewQuery(in page: PreviewInteraction, requiresDestination: Bool = false) throws {
        XCTAssertNil(page.coordinator.onOutlineMarginChange,
                     "a document without headings does not measure room for an outline")
        _ = try page.request(.readReady, until: .now + .seconds(5), script: """
            const paragraphs = Array.from(document.querySelectorAll('main > p'));
            const working = paragraphs.find(paragraph => paragraph.textContent.includes('修订位置'));
            const destination = paragraphs.find(paragraph => paragraph.textContent === 'Ordinary draft paragraph 72.');
            let previous;
            return await observe(() => {
                if (!working?.isConnected || (\(requiresDestination) && !destination?.isConnected)) throw Error();
                const rect = working.getBoundingClientRect();
                if (\(PreviewFindRanges.count) !== 2 || scrollY <= 500 || rect.bottom <= 0 || rect.top >= innerHeight) {
                    previous = undefined;
                    return null;
                }
                if (!\(requiresDestination)) return true;
                const target = destination.getBoundingClientRect();
                const geometry = [scrollY, rect.x, rect.y, rect.width, rect.height,
                                  target.x, target.y, target.width, target.height, innerWidth, innerHeight];
                if (!geometry.every(Number.isFinite) || target.height <= 0 || target.width <= 0) throw Error();
                if (previous && geometry.every((value, index) => value === previous[index])) {
                    window.__md2InteractionPage.readDestination = destination;
                    return true;
                }
                previous = geometry;
                return null;
            });
            """)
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
