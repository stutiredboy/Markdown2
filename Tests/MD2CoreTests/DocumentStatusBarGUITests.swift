import AppKit
import Combine
import SwiftUI
import WebKit
import XCTest
@testable import MD2App
@testable import MD2Core

final class DocumentStatusBarGUITests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1", "Requires AppKit and WebKit")
    }

    @MainActor func testDiscontiguousSourceSelectionCountsOnlySelectedText() throws {
        if try runInIsolatedNativeProcess(#function, childVariable: "MD2_STATUS_NATIVE_CASE") { return }
        defer { print("MD2_NATIVE_COMPLETED=\(#function)") }
        let app = NSApplication.shared
        let previousPolicy = app.activationPolicy()
        _ = app.setActivationPolicy(.regular)
        app.finishLaunching()
        defer { _ = app.setActivationPolicy(previousPolicy) }
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("StatusSelections-\(UUID())")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let source = root.appendingPathComponent("Review 📝.md")
        try "Alpha\nBravo\nCharlie".write(to: source, atomically: true, encoding: .utf8)

        let store = DocumentStore()
        store.open(source)
        let host = InteractionTestWindow(store: store)
        defer { host.close() }
        host.settings.language = .english
        host.settings.defaultMode = .write
        host.host(ContentView(document: store, settings: host.settings, onOpen: {}), width: 720)
        host.spin(until: { store.editorSession.textView?.window === host.window && store.editorJumpAnchor == nil })
        let editor = try XCTUnwrap(store.editorSession.textView)
        XCTAssertTrue(host.window.makeFirstResponder(editor))
        let alpha = NSRange(location: 0, length: 5)
        let charlie = NSRange(location: 12, length: 7)

        editor.setSelectedRange(alpha)
        _ = try visible("document-caret-position", text: "Ln 1, Col 1 – Ln 1, Col 6", in: host)
        _ = try visible("document-selection-count", text: "Selection: 1 / 3 words · 5 chars", in: host)

        let ranges = [NSValue(range: alpha), NSValue(range: charlie)]
        editor.selectedRanges = ranges
        XCTAssertEqual(editor.selectedRanges, ranges)
        let count = try visible("document-selection-count", text: "Selection: 2 / 3 words · 12 chars", in: host)
        let position = try visible("document-caret-position", text: "2 selections", in: host)
        XCTAssertLessThanOrEqual(position.maxX, count.minX)

        editor.setSelectedRange(alpha)
        _ = try visible("document-caret-position", text: "Ln 1, Col 1 – Ln 1, Col 6", in: host)
        _ = try visible("document-selection-count", text: "Selection: 1 / 3 words · 5 chars", in: host)

        editor.setSelectedRange(NSRange(location: NSMaxRange(charlie), length: 0))
        _ = try visible("document-caret-position", text: "Ln 3, Col 8", in: host)
        _ = try visible("document-word-count", text: "3 words", in: host)
    }

    @MainActor func testPrimaryValuesInfoAndConversionAt720Points() throws {
        if try runInIsolatedNativeProcess(#function, childVariable: "MD2_STATUS_NATIVE_CASE") { return }
        defer { print("MD2_NATIVE_COMPLETED=\(#function)") }
        let app = NSApplication.shared
        let previousPolicy = app.activationPolicy()
        _ = app.setActivationPolicy(.regular)
        app.finishLaunching()
        defer { _ = app.setActivationPolicy(previousPolicy) }
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("StatusBar-\(UUID())")
        defer { try? files.removeItem(at: root) }
        let folder = root.appendingPathComponent(String(repeating: "Reading notes ", count: 10))
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("Review 📝.md")
        let markdown = "# Review\r\n\r\nFirst word\r\nSecond line\r\n"
        let format = MarkdownFileFormat(encoding: .utf8, hasBOM: true, lineEnding: .crlf)
        try XCTUnwrap(format.encode(markdown)).write(to: source)

        let executable = try pausedPandocExecutable(in: root)
        let destination = folder.appendingPathComponent("Review.docx")
        let original = Data("Original file".utf8)
        try original.write(to: destination)
        let store = DocumentStore(documentConverterFactory: { PandocConverter(locatePandoc: { executable }) },
                                  pandocAvailabilityProvider: { true }, conversionDestinationPicker: { _, _ in destination })
        store.open(source)
        let host = InteractionTestWindow(store: store)
        defer { store.cancelConversion(); host.close() }
        host.settings.language = .english
        host.settings.defaultMode = .read
        host.host(ContentView(document: store, settings: host.settings, onOpen: {}), width: 720)
        let web = try XCTUnwrap(host.descendants(WKWebView.self).first)
        try host.waitForPage("document.querySelector('h1')?.textContent === 'Review'", in: web, context: "initial read")
        XCTAssertEqual(host.window.frame.width, 720, accuracy: 1)
        let readWords = try visible("document-word-count", text: "5 words", in: host)
        let readTime = try visible("document-reading-time", text: "1 min read", in: host)
        XCTAssertLessThanOrEqual(readWords.maxX, readTime.minX)
        try host.capture("status-720-read")

        let info = try find("document-info", in: host)
        XCTAssertEqual(AXUIElementPerformAction(info, kAXPressAction as CFString), .success)
        let path = try find("document-info-path", in: host)
        XCTAssertTrue(strings(of: path).contains(store.fileURL!.path), "Full path: \(strings(of: path))")
        XCTAssertTrue(strings(of: try find("document-info-encoding", in: host)).contains("UTF-8 BOM"))
        XCTAssertTrue(strings(of: try find("document-info-endings", in: host)).contains("CRLF"))
        host.window.makeKeyAndOrderFront(nil)
        if let popover = NSApp.windows.first(where: { $0 !== host.window && $0.isVisible && $0.className.contains("Popover") }) {
            popover.performClose(nil)
        }

        store.requestMode(.write)
        host.spin(until: { store.editorSession.textView?.window === host.window && store.editorJumpAnchor == nil })
        XCTAssertNil(store.editorJumpAnchor)
        let editor = try XCTUnwrap(store.editorSession.textView)
        host.window.makeFirstResponder(editor)
        let string = editor.string as NSString
        let start = NSMaxRange(string.range(of: "First "))
        let end = NSMaxRange(string.range(of: "Second"))
        editor.setSelectedRange(NSRange(location: start, length: end - start))
        let counted = DocumentStats(markdown: string.substring(with: editor.selectedRange()))
        let editPosition = try visible("document-caret-position", text: "Ln 3, Col 7 – Ln 4, Col 7", in: host)
        let editSelection = try visible("document-selection-count",
                                       text: "Selection: 2 / 5 words · \(counted.characters) chars", in: host)
        XCTAssertLessThanOrEqual(editPosition.maxX, editSelection.minX)
        try host.capture("status-720-write-selection")

        store.exportDOCX()
        let started = folder.appendingPathComponent("started")
        host.spin(until: { files.fileExists(atPath: started.path) })
        XCTAssertTrue(files.fileExists(atPath: started.path))
        let progress = try visible("document-export-progress", text: "Exporting DOCX…", in: host)
        let cancel = try find("cancel-export-conversion", in: host)
        let cancelFrame = try frame(cancel)
        XCTAssertTrue(try documentWindowFrame(in: host).contains(cancelFrame))
        XCTAssertGreaterThan(cancelFrame.width, 20)
        XCTAssertLessThanOrEqual(progress.maxX, cancelFrame.minX)
        XCTAssertEqual(AXUIElementPerformAction(cancel, kAXPressAction as CFString), .success)
        host.spin(until: { store.convertingFormat == nil })
        XCTAssertNil(store.convertingFormat)
        XCTAssertNil(store.alert)
        XCTAssertEqual(try Data(contentsOf: destination), original)
        _ = try visible("document-caret-position", text: "Ln 3, Col 7 – Ln 4, Col 7", in: host)
    }

    @MainActor func testDeferredConflictLeavesTheLongSelectionVisibleAt720Points() throws {
        if try runInIsolatedNativeProcess(#function, childVariable: "MD2_STATUS_NATIVE_CASE") { return }
        defer { print("MD2_NATIVE_COMPLETED=\(#function)") }
        try exerciseNarrowWriteConflict(interruptExport: false)
    }

    @MainActor func testExportInterruptionLeavesTheReasonAndConflictActionsVisibleAt720Points() throws {
        if try runInIsolatedNativeProcess(#function, childVariable: "MD2_STATUS_NATIVE_CASE") { return }
        defer { print("MD2_NATIVE_COMPLETED=\(#function)") }
        try exerciseNarrowWriteConflict(interruptExport: true)
    }

    @MainActor private func exerciseNarrowWriteConflict(interruptExport: Bool) throws {
        let app = NSApplication.shared
        let previousPolicy = app.activationPolicy()
        _ = app.setActivationPolicy(.regular)
        app.finishLaunching()
        defer { _ = app.setActivationPolicy(previousPolicy) }

        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("StatusConflict-\(UUID())")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let source = root.appendingPathComponent("Review 📝.md")
        let words = String(repeating: "word ", count: 28)
        let markdown = (1...1260).map { "Row \($0) " + words }.joined(separator: "\n")
            + "\n\n![Remote](http://127.0.0.1:1/unused.png)\n"
        try markdown.write(to: source, atomically: true, encoding: .utf8)
        let disk = Data(markdown.replacingOccurrences(of: "Row 1 ", with: "External Row 1 ").utf8)

        let destination = root.appendingPathComponent("Review.docx")
        let originalDestination = Data("Original export destination".utf8)
        let executable = try pausedPandocExecutable(in: root)
        let started = root.appendingPathComponent("started")
        if interruptExport {
            try originalDestination.write(to: destination)
        }
        let store = DocumentStore(documentConverterFactory: { PandocConverter(locatePandoc: { executable }) },
                                  pandocAvailabilityProvider: { true }, conversionDestinationPicker: { _, _ in destination },
                                  autosaveDelay: interruptExport ? 30 : 5)
        store.open(source)
        let window = ModeShortcutWindow(contentRect: NSRect(x: 100, y: 100, width: 720, height: 650),
                                        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        let host = InteractionTestWindow(store: store, window: window)
        host.settings.language = .english
        let contentState = DocumentWindowContentState()
        contentState.window = window
        let controller = DocumentWindow(window: window, store: store, settings: host.settings, contentState: contentState,
                                        onFileBacked: { _ in }, onFileURLChanged: {})
        defer {
            store.cancelConversion()
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            host.close()
            withExtendedLifetime(controller) {}
        }
        host.host(ContentView(document: store, settings: host.settings, onOpen: {}, contentState: contentState), width: 720)
        XCTAssertEqual(window.frame.width, 720, accuracy: 0.5)
        XCTAssertTrue(window.isVisible)
        try press("remote-images-allow", in: host)
        try press("remote-images-confirm", in: host)
        _ = try find("remote-images-status-menu", text: "Remote Images", in: host)

        host.spin(until: { store.editorSession.textView?.window === window && store.editorJumpAnchor == nil && window.attachedSheet == nil })
        let editor = try XCTUnwrap(store.editorSession.textView)
        XCTAssertTrue(window.makeFirstResponder(editor))
        let draft = "\nLocal draft edit.\n"
        editor.insertText(draft, replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        XCTAssertEqual(store.text, markdown + draft)
        XCTAssertTrue(store.isDirty)
        let string = editor.string as NSString
        let start = string.range(of: "Row 1000 ").location + 123
        let end = string.range(of: "Row 1120 ").location + 113
        let selection = NSRange(location: start, length: end - start)
        XCTAssertEqual(selection, NSRange(location: 148866, length: 17990))
        editor.setSelectedRange(selection)
        editor.scrollRangeToVisible(NSRange(location: start, length: 0))

        let positionText = "Ln 1000, Col 124 – Ln 1120, Col 114"
        let selectionText = "Selection: 3598 / 37803 words · 17869 chars"
        _ = try find("document-selection-count", text: selectionText, in: host)
        if interruptExport {
            store.exportDOCX()
            host.spin(until: { files.fileExists(atPath: started.path) })
            XCTAssertTrue(files.fileExists(atPath: started.path), "the converter must have started")
            let progress = try visible("document-export-progress", text: "Exporting DOCX…", in: host)
            let cancel = try visibleButton("cancel-export-conversion", text: "Cancel", in: host)
            XCTAssertLessThanOrEqual(progress.maxX, cancel.minX)
            try host.capture("status-720-export-progress")
            try press("cancel-export-conversion", in: host)
            host.spin(until: { store.convertingFormat == nil })
            XCTAssertNil(store.convertingFormat)
            XCTAssertFalse(store.conversionStoppedForSourceChange)
            XCTAssertEqual(try Data(contentsOf: destination), originalDestination)
            print("DOCX Cancel cleared progress and kept all \(originalDestination.count) preexisting destination bytes.")

            try files.removeItem(at: started)
            store.exportDOCX()
            host.spin(until: { files.fileExists(atPath: started.path) })
            XCTAssertTrue(files.fileExists(atPath: started.path), "the replacement export must have started")
            XCTAssertEqual(store.convertingFormat, .docx)
        }

        try disk.write(to: source, options: .atomic)
        _ = try find("conflictDiskText-0", in: host)
        try press("conflictLater", in: host)
        host.spin(until: { store.canReviewExternalConflict && window.attachedSheet == nil })
        let conflictText = "Autosave paused · View conflict"
        _ = try visibleButton("review-external-conflict", text: conflictText, in: host)
        _ = try visibleButton("remote-images-status-menu", text: "Remote Images", in: host)
        if interruptExport {
            XCTAssertNil(store.convertingFormat)
            XCTAssertTrue(store.conversionStoppedForSourceChange)
            let reason = "The document changed during export. Try exporting again to use the latest version."
            let reasonFrame = try visible("document-export-interruption", text: reason, in: host)
            let closeFrame = try visibleButton("dismiss-export-interruption", text: "Close", in: host)
            XCTAssertLessThanOrEqual(reasonFrame.maxX, closeFrame.minX)
            try host.capture("status-720-export-interrupted")
            try press("dismiss-export-interruption", in: host)
            host.spin(until: { !store.conversionStoppedForSourceChange })
            XCTAssertFalse(store.conversionStoppedForSourceChange)
            XCTAssertEqual(try Data(contentsOf: destination), originalDestination)
            print("External modification stopped DOCX export. Dismissing the reason kept the conflict and all \(originalDestination.count) destination bytes.")
        }
        let positionFrame = try visible("document-caret-position", text: positionText, in: host)
        let selectionFrame = try visible("document-selection-count", text: selectionText, in: host)
        XCTAssertLessThanOrEqual(positionFrame.maxX, selectionFrame.minX)
        XCTAssertEqual(editor.selectedRange(), selection)
        try host.capture(interruptExport ? "status-720-export-dismissed" : "status-720-deferred-selection")
        if !interruptExport { host.spin(for: 5.25) }
        XCTAssertEqual(try Data(contentsOf: source), disk)
        XCTAssertEqual(store.text, markdown + draft)

        try press("review-external-conflict", in: host)
        let diskPassage = try find("conflictDiskText-0", in: host)
        XCTAssertTrue(strings(of: diskPassage).contains { $0.contains("External Row 1 ") })
        XCTAssertEqual(try Data(contentsOf: source), disk)
        try press("conflictLater", in: host)
        host.spin(until: { store.canReviewExternalConflict && window.attachedSheet == nil })
        XCTAssertEqual(editor.selectedRange(), selection)
        if !interruptExport {
            try openRemoteImageDetails(in: host)
            XCTAssertTrue(store.canReviewExternalConflict)
        }
        print("720 pt Write showed \(positionText) and \(selectionText). The paused original retained all \(disk.count) external bytes through conflict review.")
    }

    @MainActor private func openRemoteImageDetails(in host: InteractionTestWindow) throws {
        let detailsTitle = host.settings.text(.remoteImagesDetails)
        // This AX press enters AppKit's menu tracking loop in the test process.
        // Pick the native menu item from that loop, then verify its real sheet.
        let tracking = NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)
            .sink { note in
                guard let menu = note.object as? NSMenu else { return }
                let timer = Timer(timeInterval: 0.05, target: self, selector: #selector(self.selectTrackedMenuItem(_:)),
                                  userInfo: (menu, detailsTitle), repeats: false)
                RunLoop.main.add(timer, forMode: .eventTracking)
            }
        defer { tracking.cancel() }
        try press("remote-images-status-menu", in: host)
        try press("remote-images-details-close", in: host)
    }

    @MainActor @objc private func selectTrackedMenuItem(_ timer: Timer) {
        guard let (menu, title) = timer.userInfo as? (NSMenu, String) else { return }
        let index = menu.indexOfItem(withTitle: title)
        menu.cancelTracking()
        if index >= 0 { menu.performActionForItem(at: index) }
    }

    private func pausedPandocExecutable(in directory: URL) throws -> URL {
        // Pause after staging inside the real converter's subprocess so the
        // button can be pressed deterministically on hosts without Pandoc.
        let executable = directory.appendingPathComponent("fixture-pandoc")
        try """
            #!/bin/sh
            if [ "$1" = "--version" ]; then echo 'pandoc 3.14'; exit; fi
            /usr/bin/touch started
            exec /bin/sleep 30
            """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return executable
    }

    @MainActor func testClickingShortSplitPanesChangesStatusWithoutScrolling() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("StatusFocus-\(UUID())")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let source = root.appendingPathComponent("Short.md")
        try "# Short\n\nTwo words\n".write(to: source, atomically: true, encoding: .utf8)
        let app = try await FolderTestApplication.launch(in: root, arguments: [source.path], presentationMode: .split)
        defer { app.close() }
        let window = try app.documentWindow(source, focused: true)
        let editor = try app.editor(in: window)
        let web = try app.waitFor("rendered short preview") {
            app.descendant(window) { app.attribute(kAXRoleAttribute, of: $0) as? String == "AXWebArea"
                && app.descendant($0, matching: { app.labels($0).contains("Two words") }) != nil }
        }
        let paragraph = try XCTUnwrap(app.descendant(web) {
            app.attribute(kAXRoleAttribute, of: $0) as? String == kAXStaticTextRole && app.labels($0).contains("Two words")
        })

        // WebKit's rendered accessibility tree belongs to its content process.
        // A WindowServer hit may return the native pane hosting AXWebArea.
        func splitChild(containing element: AXUIElement) -> AXUIElement? {
            var child = element
            for _ in 0..<20 {
                guard let parent = app.elementAttribute(kAXParentAttribute, of: child) else { return nil }
                if app.attribute(kAXRoleAttribute, of: parent) as? String == kAXSplitGroupRole { return child }
                child = parent
            }
            return nil
        }
        func click(in surface: AXUIElement, stage: String, count: Int64 = 1,
                   bounds: () throws -> CGRect) throws {
            try app.activateForInput()
            _ = try app.documentWindow(source, focused: true)
            let pane = try XCTUnwrap(splitChild(containing: surface), stage)
            var point = CGPoint.zero
            _ = try app.waitFor("a visible click target for \(stage)") {
                guard let rect = try? bounds(), !rect.isEmpty else { return nil }
                point = CGPoint(x: rect.midX, y: rect.midY)
                guard (try? app.frame(of: surface))?.contains(point) == true else { return nil }
                var hit: AXUIElement?
                guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
                      let hit, let hitPane = splitChild(containing: hit), CFEqual(hitPane, pane) else { return nil }
                return surface
            }
            for kind: CGEventType in [.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: kind,
                                                  mouseCursorPosition: point, mouseButton: .left))
                event.setIntegerValueField(.mouseEventClickState, value: count)
                event.post(tap: .cghidEventTap)
            }
        }

        func sourceBounds(_ target: CFRange) throws -> CGRect {
            var target = target
            let range = try XCTUnwrap(AXValueCreate(.cfRange, &target))
            var value: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(editor, kAXBoundsForRangeParameterizedAttribute as CFString,
                  range, &value) == .success, let value, CFGetTypeID(value) == AXValueGetTypeID() else { return .zero }
            var rect = CGRect.zero
            return AXValueGetValue(value as! AXValue, .cgRect, &rect) ? rect : .zero
        }

        // Hit the glyphs inside the clip view even if the text view extends
        // beyond it, then wait for the caret produced by AppKit.
        func clickSource(_ stage: String) throws {
            let target = CFRange(location: 13, length: 5) // "words"
            try click(in: editor, stage: stage) { try sourceBounds(target) }
            _ = try app.waitFor("a focused source caret inside 'words' after \(stage)") {
                guard let focused = app.focusedElement, CFEqual(focused, editor),
                      let value = app.attribute(kAXSelectedTextRangeAttribute, of: editor),
                      CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
                var caret = CFRange()
                guard AXValueGetValue(value as! AXValue, .cfRange, &caret), caret.length == 0,
                      (target.location...target.location + target.length).contains(caret.location) else { return nil }
                return editor
            }
        }

        // Deliver the word selection as a single native gesture. An AX write
        // after observing the caret can race the previous AppKit mouse-up.
        let selection = CFRange(location: 9, length: 3) // "Two"
        try click(in: editor, stage: "initial source word selection", count: 2) { try sourceBounds(selection) }
        var rangeMatches = false
        var textMatches = false
        var everRangeMatched = false
        var sourceFocused = false
        do {
            _ = try app.waitFor("the native source selection before the preview click") {
                var observed = CFRange()
                if let selected = app.attribute(kAXSelectedTextRangeAttribute, of: editor),
                   CFGetTypeID(selected) == AXValueGetTypeID(),
                   AXValueGetValue(selected as! AXValue, .cfRange, &observed) {
                    rangeMatches = observed.location == selection.location && observed.length == selection.length
                } else {
                    rangeMatches = false
                }
                everRangeMatched = everRangeMatched || rangeMatches
                textMatches = app.attribute(kAXSelectedTextAttribute, of: editor) as? String == "Two"
                sourceFocused = app.focusedElement.map { CFEqual($0, editor) } ?? false
                return rangeMatches && textMatches && sourceFocused ? editor : nil
            }
        } catch {
            print("MD2_PREVIEW_STATUS_SELECTION rangeMatches=\(rangeMatches) everRangeMatched=\(everRangeMatched) "
                  + "textMatches=\(textMatches) sourceFocused=\(sourceFocused)")
            throw error
        }
        _ = try app.element("document-selection-count", in: window)
        try click(in: web, stage: "preview paragraph") { try app.frame(of: paragraph) }
        _ = try app.element("document-reading-time", in: window)
        XCTAssertNil(app.descendant(window) { app.identifier($0) == "document-caret-position" })
        XCTAssertEqual(app.attribute(kAXSelectedTextAttribute, of: editor) as? String, "Two")

        // Inspecting the document is a third focus target. The retained source
        // selection must not reclaim the status or pull focus from its popover.
        func infoPath() -> AXUIElement? {
            app.windows.compactMap { app.descendant($0) { app.identifier($0) == "document-info-path" } }.first
        }
        try app.press(app.element("document-info", in: window))
        _ = try app.waitFor("visible document information") { infoPath() }
        _ = try app.element("document-reading-time", in: window)
        XCTAssertFalse(app.focusedElement.map { CFEqual($0, editor) } ?? false)
        // A click outside dismisses a transient popover. Wait for dismissal
        // before sending the separate click that must position the source caret.
        try click(in: web, stage: "dismiss Document Info") { try app.frame(of: paragraph) }
        _ = try app.waitFor("Document Info to dismiss before returning to source") { infoPath() == nil ? window : nil }
        try clickSource("the return from the preview")
        _ = try app.element("document-caret-position", in: window)
        XCTAssertNil(app.descendant(window) { app.identifier($0) == "document-reading-time" })
    }

    @MainActor private func visible(_ id: String, text: String, in host: InteractionTestWindow) throws -> NSRect {
        let element = try find(id, text: text, in: host)
        let frame = try frame(element)
        XCTAssertTrue(try documentWindowFrame(in: host).contains(frame), "\(text) outside window: \(frame)")
        let width = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 10)]).width
        XCTAssertGreaterThanOrEqual(frame.width + 2, width, "\(text) truncated")
        return frame
    }

    @MainActor private func visibleButton(_ id: String, text: String, in host: InteractionTestWindow) throws -> NSRect {
        let element = try find(id, text: text, in: host)
        XCTAssertEqual(attribute(kAXEnabledAttribute, of: element) as? Bool, true)
        let frame = try frame(element)
        XCTAssertFalse(frame.isEmpty)
        XCTAssertTrue(try documentWindowFrame(in: host).contains(frame), "\(text) outside window: \(frame)")
        return frame
    }

    @MainActor private func press(_ id: String, in host: InteractionTestWindow) throws {
        try press(find(id, in: host))
    }

    @MainActor private func press(_ element: AXUIElement) throws {
        AXUIElementSetMessagingTimeout(element, 1)
        let status = AXUIElementPerformAction(element, kAXPressAction as CFString)
        XCTAssertTrue(status == .success || status == .cannotComplete, "pressing \(strings(of: element)): \(status.rawValue)")
    }

    private func attribute(_ key: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, key as CFString, &value)
        return value
    }

    private func strings(of element: AXUIElement) -> [String] {
        [kAXValueAttribute, kAXDescriptionAttribute, kAXTitleAttribute].compactMap { attribute($0, of: element) as? String }
    }

    @MainActor private func documentWindowFrame(in host: InteractionTestWindow) throws -> CGRect {
        let frame = host.window.frame
        // Accessibility coordinates start at the top of the primary screen.
        let top = try XCTUnwrap(NSScreen.screens.first).frame.maxY
        return CGRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height)
    }

    private func frame(_ element: AXUIElement) throws -> CGRect {
        let pointValue = try XCTUnwrap(attribute(kAXPositionAttribute, of: element))
        let sizeValue = try XCTUnwrap(attribute(kAXSizeAttribute, of: element))
        var point = CGPoint.zero
        var size = CGSize.zero
        XCTAssertTrue(AXValueGetValue(pointValue as! AXValue, .cgPoint, &point))
        XCTAssertTrue(AXValueGetValue(sizeValue as! AXValue, .cgSize, &size))
        return CGRect(origin: point, size: size)
    }

    @MainActor private func find(_ id: String, text: String? = nil, in host: InteractionTestWindow) throws -> AXUIElement {
        let app = AXUIElementCreateApplication(getpid())
        var observed: [String] = []
        func search(_ element: AXUIElement) -> AXUIElement? {
            if attribute(kAXIdentifierAttribute, of: element) as? String == id {
                observed = strings(of: element)
                if text.map(observed.contains) ?? true { return element }
            }
            for child in attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] ?? [] {
                if let result = search(child) { return result }
            }
            return nil
        }
        var found: AXUIElement?
        host.spin(until: {
            let windows = attribute(kAXWindowsAttribute, of: app) as? [AXUIElement] ?? []
            found = windows.lazy.compactMap(search).first
            return found != nil
        })
        return try XCTUnwrap(found, "\(id) \(text ?? ""), observed \(observed), selection \(String(describing: host.store.editorSession.textView?.selectedRange()))")
    }
}
