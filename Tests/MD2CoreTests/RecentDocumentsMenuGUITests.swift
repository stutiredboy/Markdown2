import AppKit
import ApplicationServices
import Carbon
import XCTest

@testable import MD2App
@testable import MD2Core

/// Guards File ▸ Open Recent against going stale within a session.
///
/// The command tree is re-evaluated only when a setting changes, so the submenu
/// stays live only because `RecentDocumentsMenu` observes the model itself; pass
/// the entries in from the tree and it silently goes stale, which throws
/// nothing. Plain `swift test` skips this suite and CI's `gui-tests` job runs
/// it; run it locally with
/// `MD2_RUN_GUI_TESTS=1 swift test --filter RecentDocumentsMenuGUITests`.
///
/// Like `SettingsWindowPresentationGUITests` it launches a real app bundle under
/// its own bundle identifier, so it never reads or writes the developer's
/// recents. Three things about the evidence:
///
/// - Every case ends by opening the File menu and reading it. SwiftUI reconciles
///   a menu from its command tree on open, which drops anything the tree does not
///   contain, so a read of the closed menu alone could pass on an item the user
///   would not see.
/// - Waiting in between reads the closed menu. An open menu needs the app to be
///   frontmost, which someone using the machine can take away mid-run.
/// - Accessibility still answers while the screen is locked, where no menu is
///   drawn and windows report the wrong role. These cases prove the menu's
///   contents after that reconcile, not its pixels, and the missing-file and
///   language cases need an unlocked session.
final class RecentDocumentsMenuGUITests: XCTestCase {
    /// Cross-package regression: real menu dispatch, document-owned history,
    /// and saved bytes. Goldens are handwritten from the TSV below; neither
    /// converter nor table transformer computes an expected value.
    @MainActor
    func testStructuredPasteTableColumnsKeepCRLFAndIndependentUndo() throws {
        observedClipboard = true
        try NativeTestClipboard.run(#function) { scope, live in
            try exerciseStructuredTablePaste(scope, live)
        }
    }

    @MainActor private func exerciseStructuredTablePaste(_ scope: ControlledPasteboard, _ live: AppKitClipboardBoard) throws {
        let prefix = "BEFORE_SENTINEL 文😀\r\n"
        let suffix = "\r\nAFTER_SENTINEL e\u{301}" // Deliberately no final newline.
        let original = prefix + "PASTE_HERE" + suffix
        let tsv = "Name\tNote\n中文😀\tunchanged"
        let pasted = prefix + "\r\n"
            + "| Name | Note |\r\n| --- | --- |\r\n| 中文😀 | unchanged |"
            + "\r\n" + suffix
        let widened = prefix + "\r\n"
            + "| Name |  | Note |\r\n| --- | --- | --- |\r\n| 中文😀 |  | unchanged |"
            + "\r\n" + suffix
        let document = try makeDocument("notes/StructuredIntegrationCRLF.md")
        do { try Data(original.utf8).write(to: document) } catch {
            throw GuardFailure("structured paste fixture write failed")
        }
        let pid = try launch(recents: [], language: "english", appleLanguages: ["en"])
        try waitForEntries([], pid: pid, redacted: true)
        try open(document)
        try waitForEntries([document], pid: pid, redacted: true)

        let fixture = PasteDocument(pid: pid, url: document)
        var commandWindow: AXUIElement?
        var commandCount = 0
        func role(_ element: AXUIElement) -> String? { Self.stringAttribute(kAXRoleAttribute, of: element) }
        func diagnose(_ phase: StructuredPasteStage, menu: AXUIElement? = nil) {
            let active = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            print("MD2_STRUCTURED_PASTE phase=\(phase.rawValue) command=\(commandCount) foreground=\(active) "
                + "menuChildren=\(menu.map { Self.children(of: $0).count } ?? 0)")
        }
        // Open each ancestor, then fetch its current item. This also refreshes
        // native Undo/Redo targets; do not reuse a closed Edit menu's old item.
        func press(_ barTitle: String, _ path: [String]) throws {
            commandCount += 1
            NSRunningApplication(processIdentifier: pid)?.activate()
            if let commandWindow {
                XCTAssertEqual(AXUIElementPerformAction(commandWindow, kAXRaiseAction as CFString), .success)
            }
            diagnose(.beforeCommand)
            // SwiftUI may replace AX containers when tracking a submenu starts.
            // Every query walks the live app tree; never reuse an item/menu
            // obtained before an AXPress to query the resulting menu state.
            func currentBarItem() -> AXUIElement? {
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                    kAXMenuBarAttribute as CFString, &value) == .success,
                    let bar = Self.element(value) else { return nil }
                return Self.children(of: bar).first { Self.title(of: $0) == barTitle }
            }
            func namedItem(_ title: String, in menu: AXUIElement) -> AXUIElement? {
                let items = Self.children(of: menu)
                return items.first { Self.title(of: $0) == title }
                    ?? items.first { Self.title(of: $0).hasPrefix(title + " ") }
            }
            func currentMenu(_ ancestors: [String]) -> AXUIElement? {
                guard let bar = currentBarItem(),
                      var menu = Self.children(of: bar).first(where: { role($0) == (kAXMenuRole as String) }) else { return nil }
                for title in ancestors {
                    guard let item = namedItem(title, in: menu),
                          let submenu = Self.children(of: item).first(where: { role($0) == (kAXMenuRole as String) }) else { return nil }
                    menu = submenu
                }
                return menu
            }
            func waitForMenu(_ ancestors: [String]) throws {
                let deadline = Date().addingTimeInterval(5)
                while currentMenu(ancestors) == nil, Date() < deadline { usleep(50_000) }
                _ = try XCTUnwrap(currentMenu(ancestors), "structured paste submenu unavailable")
            }
            var dispatchedLeaf = false
            defer {
                // Successful selection dismisses itself. Cleanup only failed
                // navigation, resolving the current actual menu again first.
                if !dispatchedLeaf, let menu = currentMenu([]) {
                    let result = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
                    print("StructuredIntegration failure cleanup result=\(result.rawValue)")
                }
                diagnose(.afterCommand, menu: currentMenu([]))
            }
            do {
                let entry = try XCTUnwrap(currentBarItem(), "structured paste menu unavailable")
                guard AXUIElementPerformAction(entry, kAXPressAction as CFString) == .success else {
                    throw GuardFailure("structured paste menu did not open")
                }
            }
            try waitForMenu([])
            diagnose(.opened, menu: currentMenu([]))
            for (index, title) in path.enumerated() {
                let ancestors = Array(path.prefix(index))
                func currentItem() -> AXUIElement? {
                    guard let menu = currentMenu(ancestors) else { return nil }
                    return namedItem(title, in: menu)
                }
                let deadline = Date().addingTimeInterval(5)
                while currentItem().map(Self.isEnabled) != true, Date() < deadline { usleep(50_000) }
                diagnose(.beforeItem, menu: currentMenu(ancestors))
                do {
                    let target = try XCTUnwrap(currentItem(), "structured paste item unavailable")
                    guard Self.isEnabled(target) else { throw GuardFailure("structured paste item disabled") }
                    guard AXUIElementPerformAction(target, kAXPressAction as CFString) == .success else {
                        throw GuardFailure("structured paste item dispatch failed")
                    }
                }
                if index == path.count - 1 { dispatchedLeaf = true }
                else { try waitForMenu(Array(path.prefix(index + 1))) }
                diagnose(.afterItem, menu: currentMenu(ancestors))
            }
        }
        try press("Mode", ["Edit"])
        let host = try pasteEditor(fixture, mode: .edit)
        commandWindow = host.window
        let source = host.source
        func select(_ marker: String, in expected: String) throws {
            let found = (try Self.pasteText(source) as NSString).range(of: marker)
            guard found.location != NSNotFound else { throw GuardFailure("structured paste marker missing") }
            try selectPasteRange(found, matching: expected, in: host)
        }
        func waitSource(_ expected: String, stage: StructuredPasteStage) throws {
            let actual = try waitForExactPasteSource(expected, in: host, requireFocus: false)
            diagnose(stage)
            XCTAssertTrue(actual.hasPrefix(prefix) && actual.hasSuffix(suffix))
        }
        try waitSource(original, stage: .initial)
        commandCount += 1
        let marker = (original as NSString).range(of: "PASTE_HERE")
        try performPaste("Paste as Table", step: commandCount, in: host, before: original, after: pasted,
                         selection: marker, scope: scope) {
            try ClipboardRecipe.appKit(live, allowing: NativeTestClipboard.textTypes) {
                $0.setString(tsv, forType: .string)
            }
        }
        try waitSource(pasted, stage: .table)
        try select("中文😀", in: pasted)
        try press("Format", ["Table Operations", "Insert Column Right"])
        try waitSource(widened, stage: .insertColumn)
        // Delete the cell chosen by insertion, without replacing its selection.
        let bodyStart = (widened as NSString).range(of: "| 中文😀 |  | unchanged |").location
        let emptyStart = bodyStart + "| 中文😀 |".utf16.count
        let selection = try Self.pasteSelection(source)
        XCTAssertGreaterThanOrEqual(selection.location, emptyStart)
        XCTAssertLessThanOrEqual(selection.location + selection.length, emptyStart + 2)
        guard selection.location >= emptyStart, selection.location + selection.length <= emptyStart + 2 else {
            throw GuardFailure("insertion did not select the new body cell")
        }
        try press("Format", ["Table Operations", "Delete Column"])
        try waitSource(pasted, stage: .deleteColumn)
        for expected in [widened, pasted, original] {
            try press("Edit", ["Undo"])
            try waitSource(expected, stage: .undo)
        }
        for expected in [pasted, widened, pasted] {
            try press("Edit", ["Redo"])
            try waitSource(expected, stage: .redo)
        }
        try press("File", ["Save"])
        let expectedBytes = Data(pasted.utf8)
        _ = try wait("the exact structured paste save") {
            (try? Data(contentsOf: document)) == expectedBytes ? true : nil
        }
        try waitSource(pasted, stage: .saved)
    }

    private static let guardBundleIdentifier = "dev.codex.md2.recent-documents-guard"
    private static let recentsKey = "MD2.RecentDocuments"

    private var temporaryRoot: URL!
    private var appURL: URL!
    private var launchedApps: [NSRunningApplication] = []
    private var observedClipboard = false

    override func setUpWithError() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
            "Set MD2_RUN_GUI_TESTS=1 to run this File menu GUI test."
        )
        try XCTSkipUnless(
            AXIsProcessTrusted(),
            "This suite reads another process's File menu, which needs Accessibility trust for the "
                + "test runner. Grant it to the process running `swift test` (System Settings ▸ "
                + "Privacy & Security ▸ Accessibility, add your terminal), then run with "
                + "MD2_RUN_GUI_TESTS=1. This suite does not silently pass without trust."
        )

        let clean = Self.removeGuardPreferences()
        print("MD2_NATIVE phase=setup cleanGuardDomain=\(clean)")
        temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecentDocumentsMenuGUITests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)

        appURL = temporaryRoot.appendingPathComponent("Markdown2.app", isDirectory: true)
        try RuntimeAppBundleBuilder(bundleIdentifier: Self.guardBundleIdentifier)
            .build(bundleURL: appURL, executableURL: try Self.appExecutableURL())
    }

    override func tearDownWithError() throws {
        for app in launchedApps where Self.isProcessAlive(app) {
            app.forceTerminate()
        }
        let deadline = Date().addingTimeInterval(5)
        for app in launchedApps {
            while Self.isProcessAlive(app), Date() < deadline { usleep(100_000) }
            XCTAssertFalse(Self.isProcessAlive(app), "private test app survived teardown")
        }
        let exited = launchedApps.allSatisfy { !Self.isProcessAlive($0) }
        launchedApps = []

        if let temporaryRoot {
            try? FileManager.default.removeItem(at: temporaryRoot)
        }
        let clean = Self.removeGuardPreferences()
        let rootRemoved = temporaryRoot.map { !FileManager.default.fileExists(atPath: $0.path) } ?? true
        print("MD2_NATIVE phase=teardown exited=\(exited) temporaryRootRemoved=\(rootRemoved) cleanGuardDomain=\(clean)")
        if observedClipboard {
            guard Thread.isMainThread else { throw GuardFailure("clipboard teardown observation requires this test's native host thread") }
            MainActor.assumeIsolated { NativeTestClipboard.verifyLast("recentDocumentsTeardown") }
        }
    }

    func testPinyinCompositionCommitsWithSpaceAndReturn() throws {
        let pinyinID = "com.apple.inputmethod.SCIM.ITABC"
        let query: [String: Any] = [
            kTISPropertyInputSourceID as String: pinyinID,
            kTISPropertyInputSourceIsEnabled as String: true,
            kTISPropertyInputSourceIsSelectCapable as String: true
        ]
        // Carbon can return nil when there is no matching enabled input source.
        guard let sources = TISCreateInputSourceList(query as CFDictionary, false)?.takeRetainedValue(),
              let inputSource = (sources as? [TISInputSource])?.first else {
            throw XCTSkip("Enable Simplified Chinese Pinyin to run the real input-method regression.")
        }
        guard CGPreflightPostEventAccess() else {
            throw GuardFailure("Quartz keyboard events must be allowed for the real input-method test")
        }
        let originalSource = try XCTUnwrap(TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
                                         "the previous input source is required for restoration")
        defer {
            XCTAssertEqual(TISSelectInputSource(originalSource), noErr, "restore the user's input source")
            let restored = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
            XCTAssertTrue(restored.map { CFEqual($0, originalSource) } == true, "input source restoration readback")
        }

        func wait(_ label: @autoclosure () -> String, until condition: () -> Bool) throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(5))
            repeat {
                if condition(), clock.now < deadline { return }
                RunLoop.current.run(until: Date().addingTimeInterval(0.03))
            } while clock.now < deadline
            throw GuardFailure(label())
        }

        let initial = "- "
        let document = try makeDocument("notes/PinyinList.md")
        try Data(initial.utf8).write(to: document)
        // Start the app with Pinyin already selected so its first text input
        // context inherits the input source before its window takes focus.
        guard TISSelectInputSource(inputSource) == noErr else {
            throw GuardFailure("could not select Simplified Chinese Pinyin before launching the fixture")
        }
        let pid = try launch(recents: [], language: "english", appleLanguages: ["en"])
        try open(document)
        let window = try waitForWindow(pid: pid) {
            Self.title(of: $0) == document.lastPathComponent
                && Self.firstElement(ofRole: kAXTextAreaRole as String, in: $0) != nil
        }
        let editors = Self.fixtureSources(in: window)
        guard editors.count == 1, let editor = editors.first else { throw GuardFailure("Pinyin source uniqueness") }
        let app = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
        let activation = app.activate()
        let raise = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        let setFocus = AXUIElementSetAttributeValue(editor, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        XCTAssertEqual(raise, .success)
        XCTAssertEqual(setFocus, .success)
        let appElement = AXUIElementCreateApplication(pid)
        func focusSample(_ phase: NativeReadiness.Phase) -> NativeReadiness {
            var sample = NativeReadiness(phase: phase)
            sample.add(.live, Self.isProcessAlive(app))
            sample.add(.activation, activation)
            sample.add(.window, .ax(raise))
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            let (focusedWindow, windowStatus) = Self.readAXElement(kAXFocusedWindowAttribute, in: appElement)
            let (focused, focusStatus) = Self.readAXElement(kAXFocusedUIElementAttribute, in: appElement)
            let sources = Self.fixtureSources(in: window)
            sample.add(.source, sources.count > 1 ? .ambiguous : .matching(sources.count == 1))
            sample.add(.mounted, sources.first.map { CFEqual($0, editor) } == true)
            sample.add(.focusedWindow, windowStatus == .yes
                ? .matching(focusedWindow.map { CFEqual($0, window) } == true) : windowStatus)
            sample.add(.focusRead, focusStatus)
            sample.add(.focus, focused.map { CFEqual($0, editor) } == true)
            sample.add(.frontmost, front && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)
            return sample
        }
        let focusFacts: [NativeReadiness.Fact] = [.live, .frontmost, .window, .source, .mounted, .focusedWindow, .focusRead, .focus]
        var lastFocus = NativeReadiness(phase: .pinyinFocus)
        do {
            try wait("the Pinyin fixture must own keyboard focus") {
                lastFocus = focusSample(.pinyinFocus)
                return lastFocus.firstFailure(requiring: focusFacts) == nil
            }
        } catch {
            lastFocus.report(requiring: focusFacts)
            throw error
        }
        lastFocus.report(requiring: focusFacts)
        var end = CFRange(location: initial.utf16.count, length: 0)
        let caret = try XCTUnwrap(AXValueCreate(.cfRange, &end))
        guard AXUIElementSetAttributeValue(editor, kAXSelectedTextRangeAttribute as CFString, caret) == .success else {
            throw GuardFailure("Pinyin caret setup")
        }

        guard TISSelectInputSource(inputSource) == noErr else {
            throw GuardFailure("could not select Simplified Chinese Pinyin")
        }
        func inputMatches() -> Bool {
            guard let selected = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return false }
            return TISGetInputSourceProperty(selected, kTISPropertyInputSourceID)
                .map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } == pinyinID
        }
        try wait("the system must select Simplified Chinese Pinyin", until: inputMatches)

        func editorText() -> String? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(editor, kAXValueAttribute as CFString, &value) == .success
                ? value as? String : nil
        }
        let eventSource = try XCTUnwrap(CGEventSource(stateID: .combinedSessionState))
        func press(_ key: Int, flags: CGEventFlags = []) throws {
            var sample = focusSample(.pinyinKeys)
            let session = CGSessionCopyCurrentDictionary() as? [String: Any]
            sample.add(.inputSource, inputMatches())
            sample.add(.identity, (session?["kCGSSessionOnConsoleKey"] as? Bool) == true
                && (session?["kCGSessionLoginDoneKey"] as? Bool) == true
                && (session?["CGSSessionScreenIsLocked"] as? Bool) != true && CGPreflightPostEventAccess())
            let required = focusFacts + [.inputSource, .identity]
            sample.report(requiring: required)
            guard sample.firstFailure(requiring: required) == nil else {
                throw GuardFailure("keyboard focus left the isolated Pinyin fixture")
            }
            // Allocate both events before either is posted.
            let events = try [true, false].map { down in
                let event = try XCTUnwrap(CGEvent(keyboardEventSource: eventSource, virtualKey: CGKeyCode(key), keyDown: down))
                event.flags = flags
                return event
            }
            for event in events { event.post(tap: .cghidEventTap) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.07))
        }

        try wait("the editor must contain the original list marker") { editorText() == initial }
        for key in [kVK_ANSI_W, kVK_ANSI_U, kVK_ANSI_B, kVK_ANSI_I] { try press(key) }
        try wait("Pinyin did not show a provisional buffer") {
            guard let text = editorText() else { return false }
            return text != initial
        }
        let title = document.lastPathComponent
        XCTAssertEqual(Self.title(of: window), title, "marked text must leave the document clean")
        XCTAssertEqual(try Data(contentsOf: document), Data(initial.utf8))
        try press(kVK_Return)
        try wait("the first Return must commit wubi without continuing the list") {
            editorText() == "- wubi" && Self.title(of: window) == title + " *"
        }
        try press(kVK_Return)
        let continuedList = "- wubi\n- "
        try wait("only the second Return may continue the list") { editorText() == continuedList }

        try press(kVK_ANSI_S, flags: .maskCommand)
        try wait("save the continued list before testing a Chinese candidate") {
            Self.title(of: window) == title && (try? Data(contentsOf: document)) == Data(continuedList.utf8)
        }
        for key in [kVK_ANSI_N, kVK_ANSI_I, kVK_ANSI_H, kVK_ANSI_A, kVK_ANSI_O] { try press(key) }
        try wait("Pinyin did not compose nihao") {
            guard let text = editorText() else { return false }
            return text.hasPrefix(continuedList) && text != continuedList
        }
        XCTAssertEqual(Self.title(of: window), title, "the candidate must still be provisional")
        try press(kVK_Space)
        try wait("Space must commit a Chinese candidate") {
            guard let text = editorText(), text.hasPrefix(continuedList) else { return false }
            let candidate = text.dropFirst(continuedList.count)
            return !candidate.isEmpty && candidate.unicodeScalars.allSatisfy { (0x3400...0x9FFF).contains($0.value) }
                && Self.title(of: window) == title + " *"
        }
    }

    @MainActor
    func testLocalHistoryRestoresSelectedRevisionIntoAnIndependentDocumentTab() throws {
        observedClipboard = true
        try NativeTestClipboard.run(#function) { scope, live in
            try exerciseLocalHistoryPaste(scope, live)
        }
    }

    @MainActor private func exerciseLocalHistoryPaste(_ scope: ControlledPasteboard, _ live: AppKitClipboardBoard) throws {
        let attribute = Self.stringAttribute
        func descendant(of element: AXUIElement, where matches: (AXUIElement) -> Bool) -> AXUIElement? {
            if matches(element) { return element }
            for child in Self.children(of: element) {
                if let found = descendant(of: child, where: matches) { return found }
            }
            return nil
        }

        let attachment = "![Shared](assets/shared.png)"
        let historical = "# 历史版本\r\n\(attachment)\r\n历史正文 😀"
        let latest = "# New version\r\n\(attachment)\r\nEdited text 😀"
        let bom = Data([0xEF, 0xBB, 0xBF])
        let historicalBytes = bom + Data(historical.utf8)
        let latestBytes = bom + Data(latest.utf8)
        let document = try makeDocument("notes/LocalHistory.md")
        try historicalBytes.write(to: document)
        let image = document.deletingLastPathComponent().appendingPathComponent("assets/shared.png")
        let imageBytes = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jVwAAAABJRU5ErkJggg=="))
        try FileManager.default.createDirectory(at: image.deletingLastPathComponent(), withIntermediateDirectories: true)
        try imageBytes.write(to: image)


        let pid = try launch(recents: [], language: "english", appleLanguages: ["en"])
        try open(document)
        let originalWindow = try waitForWindow(pid: pid) {
            Self.title(of: $0) == document.lastPathComponent
                && Self.firstElement(ofRole: kAXTextAreaRole as String, in: $0) != nil
        }
        let source = try XCTUnwrap(Self.firstElement(ofRole: kAXTextAreaRole as String, in: originalWindow))
        func expectText(_ text: String, in editor: AXUIElement) throws {
            _ = try wait("exact editor text") {
                attribute(kAXValueAttribute, editor).flatMap { $0.utf16.elementsEqual(text.utf16) ? $0 : nil }
            }
        }
        func findHistoryElement(_ id: String) -> AXUIElement? {
            for window in Self.windows(pid: pid) {
                if let match = descendant(of: window, where: { attribute(kAXIdentifierAttribute, $0) == id }) {
                    return match
                }
            }
            return nil
        }
        func historyElement(_ id: String) throws -> AXUIElement { try wait(id) { findHistoryElement(id) } }

        try expectText(historical, in: source)
        try scope.replace(with: ClipboardRecipe.appKit(live, allowing: NativeTestClipboard.textTypes) {
            $0.setString(latest, forType: .string)
        })
        try focusEditor(source, in: originalWindow, pid: pid)
        var entireSource = CFRange(location: 0, length: historical.utf16.count)
        let selection = try XCTUnwrap(AXValueCreate(.cfRange, &entireSource))
        XCTAssertEqual(AXUIElementSetAttributeValue(source, kAXSelectedTextRangeAttribute as CFString, selection), .success)
        try scope.consume {
            try useMenu("Edit", "Paste as Plain Text", pid: pid)
            try expectText(latest, in: source)
        }
        try useMenu("File", "Save", pid: pid)
        _ = try wait("latest bytes on disk") { (try? Data(contentsOf: document)) == latestBytes ? true : nil }

        try useMenu("File", "Browse Local History…", pid: pid)
        func expectExcerpt(_ marker: String) throws {
            _ = try wait("history excerpt containing \(marker)") {
                guard let excerpt = findHistoryElement("historyRevisionExcerpt") else { return nil as AXUIElement? }
                return descendant(of: excerpt) { row in
                    [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].contains {
                        attribute($0, row)?.contains(marker) == true
                    }
                }
            }
        }
        let newest = try historyElement("historyRevision-0")
        XCTAssertEqual(AXUIElementPerformAction(newest, kAXPressAction as CFString), .success)
        try expectExcerpt("Edited text")
        let previous = try historyElement("historyRevision-1")
        XCTAssertFalse(CFEqual(newest, previous))
        XCTAssertEqual(AXUIElementPerformAction(previous, kAXPressAction as CFString), .success)
        try expectExcerpt("历史正文 😀")
        let restore = try historyElement("historyRestoreAsCopy")
        XCTAssertEqual(AXUIElementPerformAction(restore, kAXPressAction as CFString), .success)
        let filenameField = try historyElement("historyCopyFilename")
        let filename = try XCTUnwrap(attribute(kAXValueAttribute, filenameField))
        XCTAssertFalse(filename.isEmpty)
        XCTAssertNotEqual(filename, document.lastPathComponent)
        let restored = document.deletingLastPathComponent().appendingPathComponent(filename)
        let confirm = try historyElement("historyRestoreAndOpen")
        XCTAssertEqual(AXUIElementPerformAction(confirm, kAXPressAction as CFString), .success)

        let copyWindow = try waitForWindow(pid: pid) {
            Self.title(of: $0) == filename && Self.firstElement(ofRole: kAXTextAreaRole as String, in: $0) != nil
        }
        XCTAssertFalse(CFEqual(originalWindow, copyWindow))
        let copyEditor = try XCTUnwrap(Self.firstElement(ofRole: kAXTextAreaRole as String, in: copyWindow))
        try expectText(historical, in: copyEditor)
        XCTAssertEqual(try Data(contentsOf: restored), historicalBytes)
        XCTAssertEqual(try Data(contentsOf: document), latestBytes)
        XCTAssertEqual(try Data(contentsOf: image), imageBytes)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: restored.deletingLastPathComponent().path)),
                       Set([document.lastPathComponent, filename, "assets"]))

        func selectTab(_ name: String, from current: AXUIElement, to target: AXUIElement) throws {
            let tab = try wait("the native tab for \(name)") {
                guard let group = Self.firstElement(ofRole: kAXTabGroupRole, in: current) else { return nil as AXUIElement? }
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(group, kAXTabsAttribute as CFString, &value) == .success,
                      let tabs = value as? [AXUIElement] else { return nil }
                return tabs.first { Self.title(of: $0) == name }
            }
            XCTAssertEqual(AXUIElementPerformAction(tab, kAXPressAction as CFString), .success)
            let app = AXUIElementCreateApplication(pid)
            _ = try wait("the \(name) tab to own window focus") {
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success,
                      let focused = Self.element(value), CFEqual(target, focused) else { return nil as AXUIElement? }
                return focused
            }
        }
        try selectTab(document.lastPathComponent, from: copyWindow, to: originalWindow)
        try expectText(latest, in: source)
        try focusEditor(source, in: originalWindow, pid: pid)
        try useMenu("Edit", "Undo", pid: pid)
        try expectText(historical, in: source)
        try useMenu("Edit", "Redo", pid: pid)
        try expectText(latest, in: source)
        try selectTab(filename, from: originalWindow, to: copyWindow)
        try expectText(historical, in: copyEditor)
    }

    // MARK: - Editor accessibility

    func testEnglishSourceAndPopulatedFindFieldsHaveAccessibleNames() throws {
        try assertEditorAccessibleNames(language: "english", appleLanguage: "en",
                                       sourceLabel: "Markdown Source", findLabel: "Find", replacementLabel: "Replace With")
    }

    func testChineseSourceAndPopulatedFindFieldsHaveAccessibleNames() throws {
        try assertEditorAccessibleNames(language: "zhHans", appleLanguage: "zh-Hans",
                                       sourceLabel: "Markdown 源码", findLabel: "查找", replacementLabel: "替换为")
    }

    private func assertEditorAccessibleNames(
        language: String, appleLanguage: String, sourceLabel: String, findLabel: String, replacementLabel: String
    ) throws {
        let document = try makeDocument("notes/AccessibilityLabels.md")
        let original = "needle 中文 needle\n"
        try Data(original.utf8).write(to: document)
        let pid = try launch(recents: [], language: language, appleLanguages: [appleLanguage])
        try open(document)

        func string(_ attribute: String, in element: AXUIElement) -> String? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
            return value as? String
        }
        func isDocument(_ window: AXUIElement) -> Bool {
            Self.title(of: window) == document.lastPathComponent
        }
        func textFields(in element: AXUIElement) -> [AXUIElement] {
            if string(kAXRoleAttribute, in: element) == kAXTextFieldRole { return [element] }
            return Self.children(of: element).flatMap { textFields(in: $0) }
        }

        let sourceWindow = try waitForWindow(pid: pid) {
            isDocument($0) && Self.firstElement(ofRole: kAXTextAreaRole, in: $0) != nil
        }
        let source = try XCTUnwrap(Self.firstElement(ofRole: kAXTextAreaRole, in: sourceWindow))
        XCTAssertEqual(string(kAXValueAttribute, in: source), original)
        XCTAssertEqual(string(kAXDescriptionAttribute, in: source), sourceLabel)

        // AX marks Option as bit 2. Find uses plain Command+F.
        let command = try menuItem(commandCharacter: "F", pid: pid, modifiers: 2)
        XCTAssertEqual(AXUIElementPerformAction(command, kAXPressAction as CFString), .success)
        let findWindow = try waitForWindow(pid: pid) { isDocument($0) && textFields(in: $0).count == 2 }
        let fields = textFields(in: findWindow)
        XCTAssertEqual(fields.count, 2)
        let query = try XCTUnwrap(fields.first)
        let replacement = try XCTUnwrap(fields.dropFirst().first)
        let queryValue = "needle"
        let replacementValue = "替换内容"
        XCTAssertEqual(AXUIElementSetAttributeValue(query, kAXValueAttribute as CFString, queryValue as CFString), .success)
        XCTAssertEqual(AXUIElementSetAttributeValue(replacement, kAXValueAttribute as CFString, replacementValue as CFString), .success)

        // Locate both fields by content so this cannot pass using placeholder text.
        let filledWindow = try waitForWindow(pid: pid) { window in
            isDocument(window) && Set(textFields(in: window).compactMap { string(kAXValueAttribute, in: $0) })
                == Set([queryValue, replacementValue])
        }
        let filledFields = textFields(in: filledWindow)
        let filledQuery = try XCTUnwrap(filledFields.first { string(kAXValueAttribute, in: $0) == queryValue })
        let filledReplacement = try XCTUnwrap(filledFields.first { string(kAXValueAttribute, in: $0) == replacementValue })
        XCTAssertEqual(string(kAXDescriptionAttribute, in: filledQuery), findLabel)
        XCTAssertEqual(string(kAXDescriptionAttribute, in: filledReplacement), replacementLabel)
        XCTAssertEqual(string(kAXValueAttribute, in: source), original)
    }

    // MARK: - Remote-image permission

    private enum RemoteImageSurface: String {
        case banner = "remote-images-notice"
        case statusMenu = "remote-images-status-menu"
    }

    private static func remoteImageControl(_ id: String, in root: AXUIElement) -> AXUIElement? {
        if stringAttribute(kAXIdentifierAttribute, of: root) == id { return root }
        for child in children(of: root) {
            if let found = remoteImageControl(id, in: child) { return found }
        }
        return nil
    }

    private func pressRemoteImageMenuItem(
        _ id: String, title: String, in window: AXUIElement, pid: pid_t
    ) throws {
        let opener = try XCTUnwrap(Self.remoteImageControl(RemoteImageSurface.statusMenu.rawValue, in: window))
        let status = L10n.text(.remoteImagesAllowed, language: .english)
        XCTAssertTrue([kAXValueAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXTitleAttribute].contains {
            Self.stringAttribute($0, of: opener)?.contains(status) == true
        }, "The status menu must announce session permission")
        AXUIElementSetMessagingTimeout(opener, 1)
        let result = AXUIElementPerformAction(opener, kAXPressAction as CFString)
        XCTAssertTrue(result == .success || result == .cannotComplete, "The allowed status menu can be opened by AXPress")

        func action(in root: AXUIElement) -> AXUIElement? {
            if Self.stringAttribute(kAXRoleAttribute, of: root) == kAXMenuItemRole,
               Self.isEnabled(root),
               (Self.stringAttribute(kAXIdentifierAttribute, of: root) == id || Self.title(of: root) == title) {
                return root
            }
            for child in Self.children(of: root) {
                if let result = action(in: child) { return result }
            }
            return nil
        }
        let deadline = Date().addingTimeInterval(5)
        repeat {
            let roots = [opener, window, AXUIElementCreateApplication(pid)]
            if let item = roots.lazy.compactMap(action(in:)).first {
                AXUIElementSetMessagingTimeout(item, 1)
                let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
                XCTAssertTrue(result == .success || result == .cannotComplete, title)
                return
            }
            usleep(50_000)
        } while Date() < deadline
        throw GuardFailure("The allowed status menu did not expose the enabled action \(title)")
    }

    private func pressRemoteImageAppMenuRevoke(pid: pid_t) throws {
        let application = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        XCTAssertEqual(AXUIElementCopyAttributeValue(application, kAXMenuBarAttribute as CFString, &value), .success)
        let menuBar = try XCTUnwrap(Self.element(value))
        let path = ["View", "Remote Images", "Block Remote Images"]
        func item(at depth: Int) -> AXUIElement? {
            var parent = menuBar
            for title in path.prefix(depth + 1) {
                guard let item = Self.children(of: parent).first(where: { Self.title(of: $0) == title }) else { return nil }
                if title == path[depth] { return item }
                guard let menu = Self.children(of: item).first(where: {
                    Self.stringAttribute(kAXRoleAttribute, of: $0) == kAXMenuRole
                }) else { return nil }
                parent = menu
            }
            return nil
        }
        for (depth, title) in path.enumerated() {
            let deadline = Date().addingTimeInterval(5)
            while item(at: depth).map(Self.isEnabled) != true, Date() < deadline { usleep(50_000) }
            let command = try XCTUnwrap(item(at: depth), title)
            XCTAssertTrue(Self.isEnabled(command), title)
            AXUIElementSetMessagingTimeout(command, 1)
            let result = AXUIElementPerformAction(command, kAXPressAction as CFString)
            XCTAssertTrue(result == .success || result == .cannotComplete, title)
        }
    }

    func testRemoteImageNoticeFollowsSourceEdits() throws {
        let document = try makeDocument("notes/RemoteImagePresence.md")
        let noImages = "# No remote images\n\n[Ordinary link](https://example.invalid/page)\n\n![local](assets/local.png)\n"
        let withImage = noImages + "\n![pic](http://localhost:1/remote.png)\n"
        try Data(noImages.utf8).write(to: document)
        let pid = try launch(recents: [], language: "english", appleLanguages: ["en"])
        try open(document)

        func waitForSource(_ expected: String, surface: RemoteImageSurface?) throws -> AXUIElement {
            let host = try waitForWindow(pid: pid) { window in
                guard Self.title(of: window).hasPrefix(document.lastPathComponent),
                      let editor = Self.firstElement(ofRole: kAXTextAreaRole, in: window),
                      Self.stringAttribute(kAXValueAttribute, of: editor) == expected else { return false }
                let banner = Self.remoteImageControl(RemoteImageSurface.banner.rawValue, in: window)
                let statusMenu = Self.remoteImageControl(RemoteImageSurface.statusMenu.rawValue, in: window)
                return (banner != nil) == (surface == .banner) && (statusMenu != nil) == (surface == .statusMenu)
            }
            return try XCTUnwrap(Self.firstElement(ofRole: kAXTextAreaRole, in: host))
        }

        func replace(_ previous: String, with replacement: String, in editor: AXUIElement) throws {
            XCTAssertEqual(AXUIElementSetAttributeValue(editor, kAXFocusedAttribute as CFString, kCFBooleanTrue), .success)
            var range = CFRange(location: 0, length: previous.utf16.count)
            let selection = try XCTUnwrap(AXValueCreate(.cfRange, &range))
            XCTAssertEqual(AXUIElementSetAttributeValue(editor, kAXSelectedTextRangeAttribute as CFString, selection), .success)
            XCTAssertEqual(AXUIElementSetAttributeValue(editor, kAXSelectedTextAttribute as CFString, replacement as CFString), .success)
        }

        func switchMode(_ key: String, title: String) throws {
            let command = try menuItem(commandCharacter: key, pid: pid, modifiers: Int(AXMenuItemModifiers.control.rawValue))
            XCTAssertEqual(Self.title(of: command), title)
            XCTAssertEqual(AXUIElementPerformAction(command, kAXPressAction as CFString), .success)
        }

        func waitForPreview(showsBanner: Bool) throws {
            _ = try waitForWindow(pid: pid) { window in
                guard Self.title(of: window).hasPrefix(document.lastPathComponent),
                      Self.firstElement(ofRole: kAXTextAreaRole, in: window) == nil,
                      Self.firstElement(ofRole: "AXWebArea", in: window) != nil else { return false }
                return (Self.remoteImageControl(RemoteImageSurface.banner.rawValue, in: window) != nil) == showsBanner
                    && Self.remoteImageControl(RemoteImageSurface.statusMenu.rawValue, in: window) == nil
            }
        }

        let editor = try waitForSource(noImages, surface: nil)
        try replace(noImages, with: withImage, in: editor)
        _ = try waitForSource(withImage, surface: .banner)
        try switchMode("2", title: "Preview")
        try waitForPreview(showsBanner: true)

        try switchMode("3", title: "Side by Side")
        let splitEditor = try waitForSource(withImage, surface: .banner)
        try replace(withImage, with: noImages, in: splitEditor)
        _ = try waitForSource(noImages, surface: nil)
        try switchMode("2", title: "Preview")
        try waitForPreview(showsBanner: false)

        try switchMode("1", title: "Edit")
        let cleanEditor = try waitForSource(noImages, surface: nil)
        try replace(noImages, with: withImage, in: cleanEditor)
        let blocked = try waitForWindow(pid: pid) {
            Self.title(of: $0).hasPrefix(document.lastPathComponent)
                && Self.remoteImageControl("remote-images-allow", in: $0) != nil
        }
        let allow = try XCTUnwrap(Self.remoteImageControl("remote-images-allow", in: blocked))
        XCTAssertEqual(AXUIElementPerformAction(allow, kAXPressAction as CFString), .success)
        let prompt = try waitForWindow(pid: pid) { Self.remoteImageControl("remote-images-confirm", in: $0) != nil }
        let confirm = try XCTUnwrap(Self.remoteImageControl("remote-images-confirm", in: prompt))
        XCTAssertEqual(AXUIElementPerformAction(confirm, kAXPressAction as CFString), .success)
        let allowed = try waitForSource(withImage, surface: .statusMenu)
        try replace(withImage, with: noImages, in: allowed)
        let withoutImages = try waitForSource(noImages, surface: nil)

        // The status indicator goes away with the last image. The View menu
        // must still let the user revoke this document's active session grant.
        try pressRemoteImageAppMenuRevoke(pid: pid)
        try replace(noImages, with: withImage, in: withoutImages)
        _ = try waitForSource(withImage, surface: .banner)
    }

    func testRemoteImagePermissionSheetCancelsConfirmsRevokesAndClosesOnReload() throws {
        let document = try makeDocument("notes/RemoteImagePermission.md")
        let original = "# Permission test\n\n![Remote](http://localhost:1/permission.png)\n"
        try Data(original.utf8).write(to: document)
        let pid = try launch(recents: [], language: "english", appleLanguages: ["en"])
        try open(document)
        let app = AXUIElementCreateApplication(pid)

        let allow = "remote-images-allow"
        let cancel = "remote-images-cancel"
        let confirm = "remote-images-confirm"
        let statusMenu = RemoteImageSurface.statusMenu.rawValue
        let banner = RemoteImageSurface.banner.rawValue
        let attribute = Self.stringAttribute
        let control = Self.remoteImageControl
        func sheet(in window: AXUIElement) -> AXUIElement? {
            Self.firstElement(ofRole: kAXSheetRole, in: window)
        }
        func isDocument(_ window: AXUIElement) -> Bool {
            Self.title(of: window) == document.lastPathComponent
        }
        func press(_ id: String, in root: AXUIElement) throws {
            let button = try XCTUnwrap(control(id, root), id)
            XCTAssertEqual(attribute(kAXRoleAttribute, button), kAXButtonRole)
            XCTAssertEqual(AXUIElementPerformAction(button, kAXPressAction as CFString), .success, id)
        }
        func expectState(allowed: Bool, source: String) throws -> AXUIElement {
            let id = allowed ? statusMenu : allow
            let window: AXUIElement
            do {
                window = try waitForWindow(pid: pid) {
                    guard isDocument($0), sheet(in: $0) == nil, control(id, $0) != nil,
                          let editor = Self.firstElement(ofRole: kAXTextAreaRole, in: $0) else { return false }
                    return attribute(kAXValueAttribute, editor) == source
                }
            } catch {
                let current = Self.windows(pid: pid).first(where: isDocument)
                let editor = current.flatMap { Self.firstElement(ofRole: kAXTextAreaRole, in: $0) }
                throw GuardFailure("permission state: window=\(current != nil) editor=\(editor != nil) "
                    + "sourceMatches=\(editor.flatMap { attribute(kAXValueAttribute, $0) } == source) "
                    + "control=\(current.flatMap { control(id, $0) } != nil) sheet=\(current.flatMap(sheet(in:)) != nil)")
            }
            XCTAssertNil(control(allowed ? allow : statusMenu, window))
            XCTAssertEqual(control(banner, window) != nil, !allowed)
            XCTAssertEqual(try Data(contentsOf: document), Data(source.utf8))
            return window
        }
        func openPrompt(_ phase: NativeReadiness.Phase, in window: AXUIElement) throws -> AXUIElement {
            var dispatch = NativeReadiness(phase: phase)
            dispatch.add(.window, isDocument(window))
            dispatch.add(.menuItem, control(allow, window) != nil)
            let opener = try XCTUnwrap(control(allow, window), allow)
            var focusSettable = DarwinBoolean(false)
            if AXUIElementIsAttributeSettable(opener, kAXFocusedAttribute as CFString, &focusSettable) == .success,
               focusSettable.boolValue {
                XCTAssertEqual(AXUIElementSetAttributeValue(opener, kAXFocusedAttribute as CFString, kCFBooleanTrue), .success)
            }
            XCTAssertEqual(attribute(kAXRoleAttribute, opener), kAXButtonRole)
            let status = AXUIElementPerformAction(opener, kAXPressAction as CFString)
            dispatch.add(.dispatch, .ax(status))
            dispatch.report(requiring: [.window, .menuItem, .dispatch])
            guard status == .success else { throw GuardFailure("permission prompt dispatch") }

            let required: [NativeReadiness.Fact] = [.windows, .window, .sheet, .cancel, .confirm,
                                                   .cancelEnabled, .confirmEnabled, .focusRead, .focus, .sameSheet]
            return try waitForFixture(phase, requiring: required) { sample in
                let (windows, windowStatus) = Self.readAXElements(kAXWindowsAttribute, in: app)
                sample.add(.windows, windowStatus)
                let hosts = windows.filter(isDocument)
                sample.add(.window, hosts.count > 1 ? .ambiguous : .matching(hosts.count == 1 && CFEqual(hosts[0], window)))
                guard hosts.count == 1, CFEqual(hosts[0], window) else { return nil }
                let (children, childrenStatus) = Self.readAXElements(kAXChildrenAttribute, in: window)
                let sheets = children.filter { attribute(kAXRoleAttribute, $0) == kAXSheetRole }
                sample.add(.sheet, childrenStatus == .yes
                    ? (sheets.count > 1 ? .ambiguous : .matching(sheets.count == 1)) : childrenStatus)
                guard sheets.count == 1, let attached = sheets.first else { return nil }
                let cancelButtons = Self.fixtureDescendants(in: attached) {
                    attribute(kAXIdentifierAttribute, $0) == cancel && attribute(kAXRoleAttribute, $0) == kAXButtonRole
                }
                let confirmButtons = Self.fixtureDescendants(in: attached) {
                    attribute(kAXIdentifierAttribute, $0) == confirm && attribute(kAXRoleAttribute, $0) == kAXButtonRole
                }
                sample.add(.cancel, cancelButtons.count > 1 ? .ambiguous : .matching(cancelButtons.count == 1))
                sample.add(.confirm, confirmButtons.count > 1 ? .ambiguous : .matching(confirmButtons.count == 1))
                sample.add(.cancelEnabled, cancelButtons.first.map(Self.isEnabled) == true)
                sample.add(.confirmEnabled, confirmButtons.first.map(Self.isEnabled) == true)
                let (focused, focusStatus) = Self.readAXElement(kAXFocusedUIElementAttribute, in: app)
                sample.add(.focusRead, focusStatus)
                sample.add(.focus, focused.flatMap { value in cancelButtons.first.map { CFEqual(value, $0) } } == true)
                let refreshedSheets = Self.children(of: window).filter { attribute(kAXRoleAttribute, $0) == kAXSheetRole }
                sample.add(.sameSheet, refreshedSheets.count == 1 && CFEqual(refreshedSheets[0], attached))
                return attached
            }
        }

        var window = try expectState(allowed: false, source: original)
        try press(cancel, in: openPrompt(.cancelPrompt, in: window))
        window = try expectState(allowed: false, source: original)
        try press(confirm, in: openPrompt(.confirmPrompt, in: window))
        window = try expectState(allowed: true, source: original)
        try pressRemoteImageMenuItem("remote-images-revoke", title: "Block Remote Images", in: window, pid: pid)
        window = try expectState(allowed: false, source: original)

        // A clean external reload changes the document context while the
        // prompt is active. Appending in place gives the watcher one new version.
        _ = try openPrompt(.reloadPrompt, in: window)
        let addition = "\nExternal update.\n"
        do {
            let writer = try FileHandle(forWritingTo: document)
            defer { try? writer.close() }
            _ = try writer.seekToEnd()
            try writer.write(contentsOf: Data(addition.utf8))
        }
        _ = try expectState(allowed: false, source: original + addition)
    }

    func testRemoteResourceDetailsReportDoesNotFetchAndClosesOnReload() throws {
        let originalServer = try ResourceRequestServer(), replacementServer = try ResourceRequestServer()
        defer { originalServer.stop(); replacementServer.stop() }
        func waitForRequests(_ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(10)
            while !condition(), Date() < deadline { usleep(50_000) }
            return condition()
        }
        guard waitForRequests({ originalServer.port != nil && replacementServer.port != nil }),
              let originalPort = originalServer.port, let replacementPort = replacementServer.port else {
            throw GuardFailure("remote resource fixtures did not start listening")
        }
        // Use the loopback hostname so the launched app's ATS policy can
        // permit the plain HTTP fixture.
        let originalOrigin = "http://localhost:\(originalPort)"
        let replacementOrigin = "http://localhost:\(replacementPort)"
        let document = try makeDocument("notes/RemoteResourceDetails.md")
        let original = """
        # Resource details

        ![Direct](\(originalOrigin)/direct.png)

        <img src="\(originalOrigin)/raw.png?token=private-fixture" alt="Raw">
        """
        let replacement = "![Replacement](\(replacementOrigin)/replacement.png)"
        try Data(original.utf8).write(to: document)
        let pid = try launch(recents: [], language: "english", appleLanguages: ["en"])
        try open(document)

        let details = "remote-images-details"
        let close = "remote-images-details-close"
        let allow = "remote-images-allow"
        let confirm = "remote-images-confirm"
        let statusMenu = RemoteImageSurface.statusMenu.rawValue
        let banner = RemoteImageSurface.banner.rawValue
        let attribute = Self.stringAttribute
        let element = Self.remoteImageControl
        func sheet(in window: AXUIElement) -> AXUIElement? {
            Self.firstElement(ofRole: kAXSheetRole, in: window)
        }
        func isDocument(_ window: AXUIElement) -> Bool {
            Self.title(of: window) == document.lastPathComponent
        }
        func press(_ id: String, in root: AXUIElement) throws {
            let button = try XCTUnwrap(element(id, root), id)
            XCTAssertEqual(AXUIElementPerformAction(button, kAXPressAction as CFString), .success, id)
        }
        func windowWithPolicy(_ id: String, requiresPreview: Bool = false) throws -> AXUIElement {
            do {
                return try waitForWindow(pid: pid) {
                    isDocument($0) && sheet(in: $0) == nil && element(id, $0) != nil
                        && (element(banner, $0) != nil) == (id == allow)
                        && (id == statusMenu || element(details, $0).map { Self.isEnabled($0) } == true)
                        && (!requiresPreview || Self.firstElement(ofRole: "AXWebArea", in: $0) != nil)
                }
            } catch {
                throw GuardFailure("waiting for \(id) (live preview required: \(requiresPreview)): \(error)")
            }
        }
        func accessibleText(in root: AXUIElement) -> [String] {
            [attribute(kAXValueAttribute, root) ?? "", Self.title(of: root)]
                + Self.children(of: root).flatMap { accessibleText(in: $0) }
        }
        func openDetails(in window: AXUIElement, origin: String, references: Int) throws -> AXUIElement {
            if element(statusMenu, window) != nil {
                try pressRemoteImageMenuItem(details, title: "Details…", in: window, pid: pid)
            } else {
                try press(details, in: window)
            }
            let host = try waitForWindow(pid: pid) {
                guard isDocument($0), let attached = sheet(in: $0), element(close, attached) != nil,
                      let origins = element("remote-images-origins", attached),
                      let summary = attribute(kAXValueAttribute, origins) else { return false }
                return summary.contains(origin)
            }
            let detailsSheet = try XCTUnwrap(sheet(in: host))
            let origins = try XCTUnwrap(element("remote-images-origins", detailsSheet))
            let summary = try XCTUnwrap(attribute(kAXValueAttribute, origins))
            XCTAssertEqual(summary.trimmingCharacters(in: .whitespacesAndNewlines), "\(origin) — \(references)")
            let scope = accessibleText(in: detailsSheet).joined(separator: " ").lowercased()
            for text in ["css", "svg", "diagram", "blocked request count and redirect destinations are unknown"] {
                XCTAssertTrue(scope.contains(text), "Missing inspection limit \(text) in \(scope)")
            }
            return detailsSheet
        }
        func assertQuiet(_ server: ResourceRequestServer, after requestCount: Int = 0) {
            // Allow an accidental request to reach the listener before reading
            // the counter. The explicit grant below proves the same host is reachable.
            usleep(500_000)
            XCTAssertEqual(server.requests.count, requestCount)
        }

        // Enter Split via the live document's command. The window starts with
        // an untitled store and can adopt that store's presentation preference.
        _ = try windowWithPolicy(allow)
        let split = try menuItem(commandCharacter: "3", pid: pid, modifiers: Int(AXMenuItemModifiers.control.rawValue))
        XCTAssertEqual(Self.title(of: split), "Side by Side")
        XCTAssertTrue(Self.isEnabled(split))
        XCTAssertEqual(AXUIElementPerformAction(split, kAXPressAction as CFString), .success)
        let blocked = try openDetails(in: windowWithPolicy(allow, requiresPreview: true), origin: originalOrigin, references: 2)
        try press(close, in: blocked)
        assertQuiet(originalServer)
        XCTAssertEqual(try Data(contentsOf: document), Data(original.utf8))

        try press(allow, in: windowWithPolicy(allow))
        let prompt = try waitForWindow(pid: pid) {
            isDocument($0) && sheet(in: $0).flatMap { element(confirm, $0) } != nil
        }
        try press(confirm, in: XCTUnwrap(sheet(in: prompt)))
        let allowed = try windowWithPolicy(statusMenu, requiresPreview: true)
        guard waitForRequests({
            let paths = originalServer.requests.compactMap { $0.path.split(separator: "?", maxSplits: 1).first }
            return paths.contains("/direct.png") && paths.contains("/raw.png")
        }) else {
            throw GuardFailure("granted preview did not request both fixture images; observed \(originalServer.requests.map(\.path))")
        }
        let requestsBeforeInspection = originalServer.requests.count
        let allowedDetails = try openDetails(in: allowed, origin: originalOrigin, references: 2)
        try press(close, in: allowedDetails)
        assertQuiet(originalServer, after: requestsBeforeInspection)

        try pressRemoteImageMenuItem("remote-images-revoke", title: "Block Remote Images", in: windowWithPolicy(statusMenu), pid: pid)
        _ = try openDetails(in: windowWithPolicy(allow), origin: originalOrigin, references: 2)
        do {
            let writer = try FileHandle(forWritingTo: document)
            defer { try? writer.close() }
            let bytes = Data(replacement.utf8)
            try writer.write(contentsOf: bytes)
            try writer.truncate(atOffset: UInt64(bytes.count))
        }
        _ = try waitForWindow(pid: pid) {
            guard isDocument($0), sheet(in: $0) == nil, element(allow, $0) != nil,
                  let editor = Self.firstElement(ofRole: kAXTextAreaRole, in: $0) else { return false }
            return attribute(kAXValueAttribute, editor) == replacement
        }
        let updated = try openDetails(in: windowWithPolicy(allow), origin: replacementOrigin, references: 1)
        try press(close, in: updated)
        assertQuiet(replacementServer)
        XCTAssertEqual(originalServer.requests.count, requestsBeforeInspection)
    }

    // MARK: - Explicit paste menus

    @MainActor
    func testPasteMenusFollowSourceFindSettingsAndPlainShortcut() throws {
        observedClipboard = true
        try NativeTestClipboard.run(#function) { scope, live in
            try exercisePasteMenus(scope, live)
        }
    }

    @MainActor private func exercisePasteMenus(_ scope: ControlledPasteboard, _ live: AppKitClipboardBoard) throws {
        let document = try makeDocument("notes/PasteMenu.md")
        let pid = try launch(recents: [], language: "english", appleLanguages: ["en"])
        let fixture = PasteDocument(pid: pid, url: document)
        try waitForEntries([], pid: pid, redacted: true)
        try requirePasteWindows(fixture, matching: [], requireForeground: false)
        try open(document)
        try waitForEntries([document], pid: pid, redacted: true)
        try useMenu("Mode", "Edit", pid: pid)
        let host = try pasteEditor(fixture, mode: .edit, strictFocus: true)
        let initialSource = try Self.pasteText(host.source)
        guard Self.findQueries(in: host.window).isEmpty else { throw GuardFailure("Find was already present") }

        var binding = NativeFindQuery<AXUIElement>()
        var lastQuery = (count: 0, focus: false, read: NativeReadiness.Status.unknown)
        func readQuery(closed: Bool, stage: NativeReadiness.Phase, tracking menu: AXUIElement? = nil)
            throws -> NativeFindQuery<AXUIElement>.State {
            var sample = try requirePasteHost(host, phase: stage, focusRequired: false)
            let fields = Self.findQueries(in: host.window)
            let (focused, status) = Self.readAXElement(kAXFocusedUIElementAttribute, in: fixture.app)
            let ownsFocus = fields.count == 1 && focused.map {
                Self.findFieldOwnsFocus(fields[0], focused: $0, tracking: menu, pid: pid)
            } == true
            lastQuery = (fields.count, ownsFocus, status)
            let state = binding.sample(fields, host: true, closed: closed, pressed: true,
                                       matches: { CFEqual($0, $1) }, focused: { _ in ownsFocus })
            sample.add(.menuClosed, closed)
            sample.add(.query, fields.count > 1 ? .ambiguous : .matching(fields.count == 1 && state != .replaced))
            sample.add(.focusRead, status)
            if state != .waiting { sample.report(requiring: [.menuClosed, .query, .focusRead]) }
            return state
        }
        try useFixtureEditMenu(fixture, expecting: [("Find…", true)], selecting: "Find…", validate: { menu in
            try requirePasteHost(host, phase: .findFocus, menu: menu)
        }, afterPress: { witness, deadline in
            let start = ContinuousClock.now
            var state = NativeFindQuery<AXUIElement>.State.waiting
            defer {
                let elapsed = start.duration(to: .now).components
                let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
                print("MD2_FIND_PASTE phase=findFocus state=\(state.rawValue) closed=\(witness.closed) "
                    + "fields=\(lastQuery.count) focus=\(lastQuery.focus) read=\(lastQuery.read.rawValue) ms=\(ms)")
            }
            repeat {
                state = try readQuery(closed: witness.closed, stage: .findFocus)
                if state == .ready {
                    if .now < deadline { return }
                    break
                }
                guard state == .waiting else { throw GuardFailure("Find query identity did not remain unique") }
                Self.yieldPaste()
            } while .now < deadline
            throw GuardFailure("the Find field did not acquire keyboard focus after the original Edit menu closed")
        })
        let query = try XCTUnwrap(binding.field, "missing focused native Find field")
        let plain = "Paste as Plain Text", markdown = "Paste as Markdown", table = "Paste as Table"
        let synthetic = "PASTE_NATIVE_FIELD"
        try scope.replace(with: ClipboardRecipe.appKit(live, allowing: NativeTestClipboard.textTypes) {
            $0.setString(synthetic, forType: .string)
        })
        try scope.consume {
            try useFixtureEditMenu(fixture, expecting: [(plain, true), (markdown, false), (table, false)],
                selecting: plain, validate: { menu in
                    // The original Find command has already been witnessed closed.
                    guard try readQuery(closed: true, stage: .findPaste, tracking: menu) == .ready else {
                        throw GuardFailure("the original Find field lost focus before paste")
                    }
                }, afterPress: { witness, deadline in
                    repeat {
                        let state = try readQuery(closed: witness.closed, stage: .findPaste)
                        guard state == .ready || state == .waiting, binding.field.map({ CFEqual($0, query) }) == true else {
                            throw GuardFailure("the paste replaced the original Find field")
                        }
                        let unchanged = try Self.pasteText(host.source)
                        guard unchanged.utf16.elementsEqual(initialSource.utf16), !unchanged.contains(synthetic) else {
                            throw GuardFailure("plain Find paste changed the source")
                        }
                        if state == .ready, let text = Self.stringAttribute(kAXValueAttribute, of: query),
                           text.utf16.elementsEqual(synthetic.utf16), .now < deadline {
                            print("MD2_FIND_PASTE phase=result queryMatches=true sourceMatches=true")
                            return
                        }
                        Self.yieldPaste()
                    } while .now < deadline
                    throw GuardFailure("plain paste did not finish in the original Find field")
                })

            try focusEditor(host.source, in: host.window, pid: pid, strictActions: true)
            try useFixtureEditMenu(fixture, expecting: [(plain, true), (markdown, true), (table, true)],
                validate: { menu in
                    try requirePasteHost(host, phase: .pasteMenu, menu: menu)
                }, inspect: { items in
                    let item = try XCTUnwrap(items[plain])
                    var modifiers: CFTypeRef?
                    let status = AXUIElementCopyAttributeValue(item, kAXMenuItemCmdModifiersAttribute as CFString, &modifiers)
                    guard Self.commandCharacter(of: item)?.lowercased() == "v", status == .success,
                          (modifiers as? NSNumber)?.intValue == 3 else {
                        throw GuardFailure("the source Plain shortcut was not Shift-Option-Command-V")
                    }
                })

            try requirePasteHost(host, phase: .pasteMenu)
            try requirePasteWindows(fixture, matching: [host.window])
            let settings = try menuItem(commandCharacter: ",", pid: pid)
            guard AXUIElementPerformAction(settings, kAXPressAction as CFString) == .success else {
                throw GuardFailure("Settings dispatch failed")
            }
            let settingsWindow = try waitForWindow(pid: pid) {
                !CFEqual($0, host.window) && Self.stringAttribute(kAXRoleAttribute, of: $0) == kAXWindowRole
                    && Self.title(of: $0).contains("Settings")
                    && Self.firstElement(ofRole: "AXPopUpButton", in: $0) != nil
            }
            _ = try wait("the identified Settings window to gain focus") {
                let (focused, status) = Self.readAXElement(kAXFocusedWindowAttribute, in: fixture.app)
                return status == .yes && focused.map { CFEqual($0, settingsWindow) } == true ? true : nil
            }
            try useFixtureEditMenu(fixture, expecting: [(markdown, false), (table, false)], validate: { _ in
                try requirePasteWindows(fixture, matching: [host.window, settingsWindow], focused: settingsWindow)
            })
            try closePasteWindow(settingsWindow, in: fixture, leaving: [host.window])
            guard try Self.pasteText(host.source).utf16.elementsEqual(initialSource.utf16) else {
                throw GuardFailure("the original source changed before close")
            }
            try closePasteWindow(host.window, in: fixture, leaving: [])
            try useFixtureEditMenu(fixture, expecting: [(plain, false), (markdown, false), (table, false)],
                                   validate: { _ in try requirePasteWindows(fixture, matching: []) })
            print("MD2_FIND_PASTE phase=closed windows=0 noDocumentCommandsDisabled=true")
        }
    }

    private static func findQueries(in window: AXUIElement) -> [AXUIElement] {
        fixtureDescendants(in: window) { field in
            stringAttribute(kAXRoleAttribute, of: field) == kAXTextFieldRole
                && [kAXDescriptionAttribute, kAXPlaceholderValueAttribute].contains {
                    stringAttribute($0, of: field) == "Find"
                }
        }
    }

    private static func findFieldOwnsFocus(_ field: AXUIElement, focused: AXUIElement, tracking: AXUIElement?,
                                           pid: pid_t) -> Bool {
        if CFEqual(field, focused) { return true }
        var focusedValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(field, kAXFocusedAttribute as CFString, &focusedValue) == .success,
              focusedValue as? Bool == true else { return false }
        var element = focused
        for _ in 0..<16 {
            if CFEqual(field, element) || tracking.map({ CFEqual($0, element) }) == true { return true }
            var owner: pid_t = 0
            guard AXUIElementGetPid(element, &owner) == .success, owner == pid,
                  let parent = readAXElement(kAXParentAttribute, in: element).0,
                  !CFEqual(parent, element) else { return false }
            element = parent
        }
        return false
    }

    private func requirePasteWindows(_ fixture: PasteDocument, matching expected: [AXUIElement],
                                     focused: AXUIElement? = nil, requireForeground: Bool = true) throws {
        let (windows, status) = Self.readAXElements(kAXWindowsAttribute, in: fixture.app)
        guard status == .yes || (status == .no && expected.isEmpty), windows.count == expected.count,
              expected.allSatisfy({ window in windows.filter { CFEqual($0, window) }.count == 1 }),
              !requireForeground || NSWorkspace.shared.frontmostApplication?.processIdentifier == fixture.pid else {
            throw GuardFailure("the paste menu fixture window set or foreground changed")
        }
        if let focused {
            let (actual, read) = Self.readAXElement(kAXFocusedWindowAttribute, in: fixture.app)
            guard read == .yes, actual.map({ CFEqual($0, focused) }) == true else {
                throw GuardFailure("the paste menu fixture lost its expected focused window")
            }
        }
    }

    private func closePasteWindow(_ window: AXUIElement, in fixture: PasteDocument, leaving: [AXUIElement]) throws {
        try requirePasteWindows(fixture, matching: [window] + leaving, focused: window)
        let (button, status) = Self.readAXElement(kAXCloseButtonAttribute, in: window)
        guard status == .yes, let button, AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
            throw GuardFailure("native fixture window close failed")
        }
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            let (windows, status) = Self.readAXElements(kAXWindowsAttribute, in: fixture.app)
            guard status == .yes || (status == .no && leaving.isEmpty),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == fixture.pid,
                  windows.allSatisfy({ current in ([window] + leaving).contains { CFEqual($0, current) } }) else {
                throw GuardFailure("unexpected window or foreground change during fixture close")
            }
            if !windows.contains(where: { CFEqual($0, window) }) {
                try requirePasteWindows(fixture, matching: leaving)
                let (focused, _) = Self.readAXElement(kAXFocusedWindowAttribute, in: fixture.app)
                if (leaving.isEmpty || focused.map({ CFEqual($0, leaving[0]) }) == true), .now < deadline { return }
            } else {
                guard Self.firstElement(ofRole: kAXSheetRole, in: window) == nil else {
                    throw GuardFailure("unexpected sheet during fixture close")
                }
            }
            Self.yieldPaste()
        } while .now < deadline
        throw GuardFailure("the original fixture window did not close")
    }

    /// This single test needs a jointly validated menu snapshot and observes
    /// the actual menu selected by AX. Other paste tests keep their own path.
    private func useFixtureEditMenu(_ fixture: PasteDocument, expecting expected: [(String, Bool)],
                                    selecting selection: String? = nil,
                                    validate: (AXUIElement?) throws -> Void,
                                    inspect: ([String: AXUIElement]) throws -> Void = { _ in },
                                    afterPress: (MenuCloseWitness, ContinuousClock.Instant) throws -> Void = { _, _ in })
        throws {
        func editMenu() throws -> (AXUIElement, AXUIElement) {
            let (bar, status) = Self.readAXElement(kAXMenuBarAttribute, in: fixture.app)
            guard status == .yes, let bar else { throw GuardFailure("fixture menu bar unavailable") }
            let entries = Self.children(of: bar).filter { Self.title(of: $0) == "Edit" }
            guard entries.count == 1, let entry = entries.first else { throw GuardFailure("fixture Edit was not unique") }
            let menus = Self.children(of: entry).filter { Self.stringAttribute(kAXRoleAttribute, of: $0) == kAXMenuRole }
            guard menus.count == 1, let menu = menus.first else { throw GuardFailure("fixture Edit menu was not unique") }
            return (entry, menu)
        }
        func items(in menu: AXUIElement) throws -> [String: AXUIElement]? {
            let (children, status) = Self.readAXElements(kAXChildrenAttribute, in: menu)
            guard status == .yes else { return nil }
            var result: [String: AXUIElement] = [:]
            for (title, enabled) in expected {
                let matches = children.filter { Self.title(of: $0) == title }
                guard matches.count < 2 else { throw GuardFailure("fixture Edit leaf was ambiguous") }
                var value: CFTypeRef?
                guard let item = matches.first, Self.stringAttribute(kAXRoleAttribute, of: item) == kAXMenuItemRole,
                      AXUIElementCopyAttributeValue(item, kAXEnabledAttribute as CFString, &value) == .success,
                      value as? Bool == enabled else { return nil }
                result[title] = item
            }
            return result
        }
        let deadline = ContinuousClock.now + .seconds(5)
        var entry: AXUIElement?
        repeat {
            try validate(nil)
            let (candidate, menu) = try editMenu()
            if try items(in: menu) != nil, .now < deadline {
                entry = candidate
                break
            }
            Self.yieldPaste()
        } while .now < deadline
        guard let entry, AXUIElementPerformAction(entry, kAXPressAction as CFString) == .success else {
            throw GuardFailure("fixture Edit failed its joint preflight or did not open")
        }
        let (actualEntry, menu) = try editMenu()
        var tracking = true
        defer {
            if tracking, NSWorkspace.shared.frontmostApplication?.processIdentifier == fixture.pid,
               let current = try? editMenu(), CFEqual(menu, current.1) {
                AXUIElementPerformAction(menu, kAXCancelAction as CFString)
            }
        }
        try validate(menu)
        guard let live = try items(in: menu), .now < deadline else {
            throw GuardFailure("the tracked Edit menu did not match the fixture")
        }
        try inspect(live)
        try MenuCloseWitness(menu).observe(pid: fixture.pid) { witness in
            try validate(menu)
            let (currentEntry, currentMenu) = try editMenu()
            guard CFEqual(actualEntry, currentEntry), CFEqual(menu, currentMenu),
                  let current = try items(in: currentMenu), live.allSatisfy({ key, item in
                      current[key].map { CFEqual($0, item) } == true
                  }), .now < deadline else { throw GuardFailure("fixture Edit menu or leaf was replaced") }
            if let selection {
                let leaf = try XCTUnwrap(current[selection], "fixture Edit leaf unavailable")
                let dispatchDeadline = ContinuousClock.now + .seconds(5)
                tracking = false
                let status = AXUIElementPerformAction(leaf, kAXPressAction as CFString)
                print("MD2_FIND_PASTE phase=dispatch result=\(NativeReadiness.Status.ax(status).rawValue)")
                guard status == .success else { throw GuardFailure("fixture Edit command dispatch failed") }
                try afterPress(witness, dispatchDeadline)
            } else {
                tracking = false
                guard AXUIElementPerformAction(menu, kAXCancelAction as CFString) == .success else {
                    throw GuardFailure("the inspected fixture Edit menu did not cancel")
                }
                while !witness.closed, .now < deadline { Self.yieldPaste() }
                guard witness.closed, .now < deadline else { throw GuardFailure("no fixture Edit close notification") }
                try validate(nil)
                print("MD2_FIND_PASTE phase=inspection items=\(current.count) closed=true")
            }
        }
    }

    @MainActor
    func testPasteSourceCommandsUndoFallbackAndReadSplitBoundaries() throws {
        observedClipboard = true
        try NativeTestClipboard.run(#function) { scope, live in
            try exercisePasteModeRoundTrip(scope, live)
        }
    }

    @MainActor private func exercisePasteModeRoundTrip(_ scope: ControlledPasteboard, _ live: AppKitClipboardBoard) throws {
        let document = try makeDocument("notes/PasteRoundTrip.md")
        let pid = try launch(recents: [], language: "english", appleLanguages: ["en"])
        try waitForEntries([], pid: pid, redacted: true)
        try open(document)
        try waitForEntries([document], pid: pid, redacted: true)
        let fixture = PasteDocument(pid: pid, url: document)
        let app = fixture.app
        func selectMode(_ command: String, phase: NativeReadiness.Phase) throws {
            try useMenu("Mode", command, pid: pid, fixture: MenuFixture(beforeDispatch: {
                let (current, status) = Self.readAXElement(kAXFocusedWindowAttribute, in: app)
                var sample = NativeReadiness(phase: phase)
                sample.add(.frontmost, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)
                sample.add(.focusedWindow, status == .yes ? .matching(current.map(fixture.matches) == true) : status)
                sample.add(.menuItem, true)
                sample.report(requiring: [.frontmost, .focusedWindow, .menuItem])
                guard sample.firstFailure(requiring: [.frontmost, .focusedWindow]) == nil else {
                    throw GuardFailure("mode command lost its fixture window")
                }
            }, dispatchResult: { status in
                var sample = NativeReadiness(phase: phase)
                sample.add(.dispatch, .ax(status))
                sample.add(.modeCommand, .unknown)
                sample.report(requiring: [.dispatch])
            }))
        }
        var step = 0
        func paste(_ title: String, plain: String, html: String? = nil, source: PasteSourceHost,
                   before: String, after: String, notice: L10nKey? = nil) throws {
            step += 1
            let types = NativeTestClipboard.textTypes.union(html == nil ? [] : NativeTestClipboard.htmlTypes)
            try performPaste(title, step: step, in: source, before: before, after: after,
                             selection: NSRange(location: 0, length: before.utf16.count), notice: notice,
                             scope: scope) {
                try ClipboardRecipe.appKit(live, allowing: types) { board in
                    let item = NSPasteboardItem()
                    guard item.setString(plain, forType: .string) else { return false }
                    if let html, !item.setData(Data(html.utf8), forType: .html) { return false }
                    return board.writeObjects([item])
                }
            }
        }
        try selectMode("Edit", phase: .edit)
        var source = try pasteEditor(fixture, mode: .edit)
        let original = try Self.pasteText(source.source)
        guard let disk = try? Data(contentsOf: document) else { throw GuardFailure("paste fixture read failed") }
        let expectedInitial = Data("# \(document.lastPathComponent)\n".utf8)
        guard disk == expectedInitial, Data(original.utf8) == disk else {
            throw GuardFailure("paste initial bytes: diskMatch=\(disk == expectedInitial) sourceMatch=\(Data(original.utf8) == disk)")
        }
        let url = "https://example.com"
        try paste("Paste as Plain Text", plain: url, source: source, before: original, after: url)
        try useMenu("Edit", "Undo", pid: pid)
        try waitForExactPasteSource(original, in: source)
        try useMenu("Edit", "Redo", pid: pid)
        try waitForExactPasteSource(url, in: source)
        let table = "| H | B |\n| --- | --- |\n| 1 | 2 |"
        try paste("Paste as Table", plain: "H\tB\n1\t2", source: source, before: url, after: table)
        XCTAssertTrue(MarkdownRenderer().render(try Self.pasteText(source.source)).body.contains("<table"))
        try useMenu("Edit", "Undo", pid: pid)
        try waitForExactPasteSource(url, in: source)
        let bold = "**Bold**"
        try paste("Paste as Markdown", plain: "Bold", html: "<p><strong>Bold</strong></p>", source: source,
                  before: url, after: bold)
        let literal = #"\!&#91;x&#93;&#40;https\://example\.com&#41;"#
        let image = "![x](https://example.com)"
        try paste("Paste as Markdown", plain: image, html: "<img src='https://example.com'>", source: source,
                  before: bold, after: literal, notice: .pasteLiteralFallbackNotice)
        let rendered = MarkdownRenderer().render(try Self.pasteText(source.source)).body
        XCTAssertTrue(RenderedPlainText.extract(from: rendered).utf16.elementsEqual(image.utf16))
        XCTAssertFalse(rendered.contains("<img"))
        // Empty input must not delete a full selection or create an undo step.
        try paste("Paste as Plain Text", plain: "", source: source, before: literal, after: literal,
                  notice: .pasteUnavailableNotice)
        try useMenu("Edit", "Undo", pid: pid)
        try waitForExactPasteSource(bold, in: source)
        // Read retains source but offers no source-only paste command.
        try selectMode("Preview", phase: .preview)
        let (previewWindow, _) = try pasteSurface(fixture, mode: .preview)
        try useMenu("Edit", pid: pid, closeIn: previewWindow) { item in
            _ = try item("Paste as Markdown", false)
            _ = try item("Paste as Table", false)
        }
        // Split re-hosts the retained editor and accepts a fresh command.
        try selectMode("Side by Side", phase: .split)
        source = try pasteEditor(fixture, mode: .split)
        try paste("Paste as Plain Text", plain: "split source", source: source, before: bold, after: "split source")
    }

    private enum StructuredPasteStage: String {
        case beforeCommand, opened, beforeItem, afterItem, afterCommand
        case initial, table, insertColumn, deleteColumn, undo, redo, saved
    }

    private final class PasteDocument {
        let pid: pid_t
        let app: AXUIElement
        let url: URL
        var window: AXUIElement?
        var sawDocumentURL = false

        init(pid: pid_t, url: URL) {
            self.pid = pid
            app = AXUIElementCreateApplication(pid)
            self.url = url.resolvingSymlinksInPath()
        }

        func matches(_ window: AXUIElement) -> Bool {
            let title = RecentDocumentsMenuGUITests.title(of: window)
            return title == url.lastPathComponent || title == url.lastPathComponent + " *"
        }
    }

    private struct PasteSourceHost {
        let document: PasteDocument
        let mode: NativeReadiness.Phase
        let window: AXUIElement
        let source: AXUIElement
    }

    private static let pasteSurfaceFacts: [NativeReadiness.Fact] =
        [.windows, .window, .role, .identity, .document, .source, .preview]

    private static func samplePasteSurface(_ fixture: PasteDocument, mode: NativeReadiness.Phase,
                                           sample: inout NativeReadiness) -> (AXUIElement, AXUIElement?)? {
        let (windows, status) = readAXElements(kAXWindowsAttribute, in: fixture.app)
        sample.add(.windows, status)
        let matches = windows.filter(fixture.matches)
        sample.add(.window, matches.count > 1 ? .ambiguous : .matching(matches.count == 1))
        guard matches.count == 1, let window = matches.first else { return nil }
        var actualPID: pid_t = 0
        sample.add(.identity, AXUIElementGetPid(window, &actualPID) == .success && actualPID == fixture.pid
            && (fixture.window.map { CFEqual($0, window) } ?? true))
        sample.add(.role, stringAttribute(kAXRoleAttribute, of: window) == kAXWindowRole)
        var raw: CFTypeRef?
        let address = AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &raw)
        let path = raw as? String
        if address == .success, let path, !path.isEmpty {
            fixture.sawDocumentURL = true
            let current = URL(string: path)
            sample.add(.document, current?.isFileURL == true && current?.resolvingSymlinksInPath() == fixture.url)
        } else {
            sample.add(.document, !fixture.sawDocumentURL && [.success, .noValue, .attributeUnsupported].contains(address))
        }
        let sources = fixtureSources(in: window)
        sample.add(.source, sources.count > 1 ? .ambiguous : .matching(sources.count == (mode == .preview ? 0 : 1)))
        sample.add(.preview, (firstElement(ofRole: "AXWebArea", in: window) != nil) == (mode != .edit))
        return (window, sources.first)
    }

    private func pasteSurface(_ fixture: PasteDocument, mode: NativeReadiness.Phase)
        throws -> (AXUIElement, AXUIElement?) {
        let result = try waitForFixture(mode, requiring: Self.pasteSurfaceFacts) {
            Self.samplePasteSurface(fixture, mode: mode, sample: &$0)
        }
        fixture.window = result.0
        return result
    }

    private func pasteEditor(_ fixture: PasteDocument, mode: NativeReadiness.Phase,
                             strictFocus: Bool = false) throws -> PasteSourceHost {
        let (window, source) = try pasteSurface(fixture, mode: mode)
        let editor = try XCTUnwrap(source, "unique mounted paste source")
        try focusEditor(editor, in: window, pid: fixture.pid, strictActions: strictFocus)
        let host = PasteSourceHost(document: fixture, mode: mode, window: window, source: editor)
        try requirePasteHost(host, phase: .pasteSelection)
        return host
    }

    @discardableResult
    private func requirePasteHost(_ host: PasteSourceHost, phase: NativeReadiness.Phase,
                                  focusRequired: Bool = true, menu: AXUIElement? = nil) throws -> NativeReadiness {
        let fixture = host.document
        var sample = NativeReadiness(phase: phase)
        let surface = Self.samplePasteSurface(fixture, mode: host.mode, sample: &sample)
        sample.add(.mounted, surface?.1.map { CFEqual($0, host.source) } == true)
        let (window, windowStatus) = Self.readAXElement(kAXFocusedWindowAttribute, in: fixture.app)
        sample.add(.focusedWindow, windowStatus == .yes ? .matching(window.map { CFEqual($0, host.window) } == true) : windowStatus)
        let (focus, focusStatus) = Self.readAXElement(kAXFocusedUIElementAttribute, in: fixture.app)
        sample.add(.focusRead, focusStatus)
        var editorFocused = focus.map { CFEqual($0, host.source) } == true
        if !editorFocused, let focus, let menu {
            let trackingFocus = !Self.fixtureDescendants(in: menu) { CFEqual($0, focus) }.isEmpty
            var value: CFTypeRef?
            // Tracking may expose a menu element as AX focus. Independently
            // verify AXFocused on the original source before dispatch.
            editorFocused = trackingFocus && AXUIElementCopyAttributeValue(host.source,
                kAXFocusedAttribute as CFString, &value) == .success && value as? Bool == true
        }
        sample.add(.focus, editorFocused)
        sample.add(.frontmost, NSWorkspace.shared.frontmostApplication?.processIdentifier == fixture.pid)
        let required = Self.pasteSurfaceFacts + [.mounted, .focusedWindow, .frontmost]
            + (focusRequired ? [.focusRead, .focus] : [])
        if sample.firstFailure(requiring: required) != nil {
            sample.report(requiring: required)
            throw GuardFailure("paste lost its original native host")
        }
        return sample
    }

    private static func pasteText(_ source: AXUIElement) throws -> String {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(source, kAXValueAttribute as CFString, &value)
        guard status == .success, let text = value as? String else {
            throw GuardFailure("paste source value unavailable")
        }
        return text
    }

    private static func pasteSelection(_ source: AXUIElement) throws -> NSRange {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(source, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else {
            throw GuardFailure("paste source selection unavailable")
        }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else {
            throw GuardFailure("paste source selection is not a usable range")
        }
        return NSRange(location: range.location, length: range.length)
    }

    private func selectPasteRange(_ range: NSRange, matching expected: String, in host: PasteSourceHost) throws {
        try requirePasteHost(host, phase: .pasteSelection)
        guard try Self.pasteText(host.source).utf16.elementsEqual(expected.utf16),
              NSMaxRange(range) <= expected.utf16.count else {
            throw GuardFailure("paste pre-state or requested selection was wrong")
        }
        var native = CFRange(location: range.location, length: range.length)
        let value = try XCTUnwrap(AXValueCreate(.cfRange, &native))
        let result = AXUIElementSetAttributeValue(host.source, kAXSelectedTextRangeAttribute as CFString, value)
        guard result == .success else { throw GuardFailure("paste selection setter: \(NativeReadiness.Status.ax(result).rawValue)") }
        let deadline = ContinuousClock.now + .seconds(5)
        try waitForPasteSelection(range, matching: expected, in: host, until: deadline)
    }

    private func waitForPasteSelection(_ range: NSRange, matching expected: String, in host: PasteSourceHost,
                                       until deadline: ContinuousClock.Instant) throws {
        repeat {
            try requirePasteHost(host, phase: .pasteSelection)
            guard try Self.pasteText(host.source).utf16.elementsEqual(expected.utf16) else {
                throw GuardFailure("paste pre-state changed while selecting")
            }
            if try Self.pasteSelection(host.source) == range, .now < deadline { return }
            Self.yieldPaste()
        } while .now < deadline
        throw GuardFailure("paste selection readback did not match")
    }

    private static func yieldPaste() {
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.03))
    }

    @discardableResult
    private func waitForExactPasteSource(_ expected: String, in host: PasteSourceHost,
                                         requireFocus: Bool = true) throws -> String {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            try requirePasteHost(host, phase: .pasteResult, focusRequired: requireFocus)
            let actual = try Self.pasteText(host.source)
            if actual.utf16.elementsEqual(expected.utf16), .now < deadline { return actual }
            Self.yieldPaste()
        } while .now < deadline
        throw GuardFailure("paste or undo source did not exactly match")
    }

    private static func hasPasteNotice(_ key: L10nKey, in window: AXUIElement) -> Bool {
        let text = L10n.text(key, language: .english)
        return !fixtureDescendants(in: window) {
            let value = stringAttribute(kAXValueAttribute, of: $0) ?? title(of: $0)
            return value.contains(text)
        }.isEmpty
    }

    @MainActor private func performPaste(_ title: String, step: Int, in host: PasteSourceHost,
                                         before: String, after: String, selection: NSRange,
                                         notice: L10nKey? = nil, scope: ControlledPasteboard,
                                         recipe: () throws -> ClipboardRecipe) throws {
        print("MD2_PASTE step=\(step) mode=\(host.mode.rawValue) phase=prepare")
        try selectPasteRange(selection, matching: before, in: host)
        print("MD2_PASTE step=\(step) mode=\(host.mode.rawValue) selection=yes foreground=yes mounted=yes")
        try scope.replace(with: recipe())
        try scope.consume {
            func verifySelection(_ menu: AXUIElement?) throws -> NativeReadiness {
                var sample = try requirePasteHost(host, phase: .pasteMenu, menu: menu)
                sample.add(.selection, try Self.pasteSelection(host.source) == selection)
                sample.add(.sourceValue, try Self.pasteText(host.source).utf16.elementsEqual(before.utf16))
                let required: [NativeReadiness.Fact] = [.selection, .sourceValue]
                guard sample.firstFailure(requiring: required) == nil else {
                    sample.report(requiring: required)
                    throw GuardFailure("paste command lost its original selection or source value")
                }
                return sample
            }
            try useMenu("Edit", title, pid: host.document.pid, fixture: MenuFixture(beforeDispatch: {},
                dispatchResult: { status in
                    print("MD2_PASTE step=\(step) mode=\(host.mode.rawValue) dispatch=\(NativeReadiness.Status.ax(status).rawValue)")
                }, pasteSelection: verifySelection))

            let start = ContinuousClock.now
            let deadline = start + .seconds(5)
            var observed: NativePasteValue = .unreadable
            var notified = false
            defer {
                let elapsed = start.duration(to: .now).components
                let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
                print("MD2_PASTE step=\(step) mode=\(host.mode.rawValue) value=\(observed.rawValue) notice=\(notified) ms=\(ms)")
            }
            repeat {
                try requirePasteHost(host, phase: .pasteResult)
                observed = NativePasteValue.classify(try? Self.pasteText(host.source), before: before, after: after)
                guard observed == .original || observed == .target else {
                    throw GuardFailure("paste command produced an unreadable or unexpected source value")
                }
                let rejected = [L10nKey.pasteCancelledNotice, .pasteUnsafeContextNotice, .pasteLimitNotice]
                    .contains { Self.hasPasteNotice($0, in: host.window) }
                guard !rejected else { throw GuardFailure("paste command reported cancellation or rejection") }
                notified = notice.map { Self.hasPasteNotice($0, in: host.window) } ?? false
                if observed == .target, notice == nil || notified, .now < deadline { return }
                Self.yieldPaste()
            } while .now < deadline
            throw GuardFailure("paste command did not publish the required result")
        }
    }

    // MARK: - Live list

    // T package owns only these table-menu cases/helpers. The existing launch,
    // AX prerequisites, waits and non-table cases remain shared and unchanged.
    func testTableMenuFollowsOpeningSwitchingAndClosingDocuments() throws {
        let first = try makeDocument("notes/TableFirst.md")
        let second = try makeDocument("notes/TableSecond.md")
        let pid = try launch(recents: [], language: "english", appleLanguages: ["en"])
        try waitForEntries([], pid: pid)
        XCTAssertTrue(Self.windows(pid: pid).isEmpty)
        try waitForTableCommandsEnabled(false, pid: pid)
        try open(first)
        try waitForEntries([first], pid: pid)
        try waitForTableCommandsEnabled(true, pid: pid)
        try open(second)
        try waitForEntries([second, first], pid: pid)
        try waitForTableCommandsEnabled(true, pid: pid)
        XCTAssertEqual(AXUIElementPerformAction(try menuItem(commandCharacter: "W", pid: pid), kAXPressAction as CFString), .success)
        usleep(300_000)
        try waitForTableCommandsEnabled(true, pid: pid)
        XCTAssertEqual(AXUIElementPerformAction(try menuItem(commandCharacter: "W", pid: pid), kAXPressAction as CFString), .success)
        try waitForTableCommandsEnabled(false, pid: pid)
        try assertOpenedTableCommandsEnabled(false, pid: pid)
    }

    func testTableMenuEnablesAfterFirstOpenWithoutSettingsChange() throws {
        let document = try makeDocument("notes/TableFirstOpen.md")
        let pid = try launch(recents: [], language: "english", appleLanguages: ["en"])
        try waitForEntries([], pid: pid)
        try waitForTableCommandsEnabled(false, pid: pid)
        try open(document)
        try waitForEntries([document], pid: pid)
        try waitForTableCommandsEnabled(true, pid: pid)
        try assertOpenedTableCommandsEnabled(true, pid: pid)
    }

    func testTableMenuDisablesWhenSettingsTakesFocus() throws {
        let document = try makeDocument("notes/TableBehindSettings.md")
        let pid = try launch(recents: [], language: "english", appleLanguages: ["en"])
        try open(document)
        try waitForEntries([document], pid: pid)
        try waitForTableCommandsEnabled(true, pid: pid)
        NSRunningApplication(processIdentifier: pid)?.activate()
        let settings = try menuItem(commandCharacter: ",", pid: pid)
        AXUIElementSetMessagingTimeout(settings, 2)
        XCTAssertEqual(AXUIElementPerformAction(settings, kAXPressAction as CFString), .success)
        _ = try waitForWindow(pid: pid) {
            Self.title(of: $0).contains("Settings") && Self.firstElement(ofRole: "AXPopUpButton", in: $0) != nil
        }
        try waitForTableCommandsEnabled(false, pid: pid)
        try assertOpenedTableCommandsEnabled(false, pid: pid)
    }

    private func tableMenu(pid: pid_t) throws -> (bar: AXUIElement, menu: AXUIElement, item: AXUIElement, submenu: AXUIElement) {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXMenuBarAttribute as CFString, &value) == .success,
              let bar = Self.element(value) else { throw GuardFailure("no menu bar for table commands") }
        for item in Self.children(of: bar) {
            for menu in Self.children(of: item) {
                if let table = Self.children(of: menu).first(where: { Self.title(of: $0) == "Table Operations" }),
                   let submenu = Self.children(of: table).first {
                    return (item, menu, table, submenu)
                }
            }
        }
        throw GuardFailure("no Format > Table Operations submenu")
    }

    private func waitForTableCommandsEnabled(_ expected: Bool, pid: pid_t) throws {
        let deadline = Date().addingTimeInterval(5)
        repeat {
            if let menu = try? tableMenu(pid: pid) {
                let items = Self.children(of: menu.submenu)
                if items.count == 6, items.allSatisfy({ Self.isEnabled($0) == expected }) { return }
            }
            usleep(50_000)
        } while Date() < deadline
        XCTFail("Table Operations enabled state did not become \(expected)")
        throw GuardFailure("table menu state did not converge")
    }

    private func assertOpenedTableCommandsEnabled(_ expected: Bool, pid: pid_t) throws {
        let menu = try tableMenu(pid: pid)
        NSRunningApplication(processIdentifier: pid)?.activate()
        XCTAssertEqual(AXUIElementPerformAction(menu.bar, kAXPressAction as CFString), .success)
        defer { AXUIElementPerformAction(menu.menu, kAXCancelAction as CFString) }
        XCTAssertEqual(AXUIElementPerformAction(menu.item, kAXPressAction as CFString), .success)
        try waitForTableCommandsEnabled(expected, pid: pid)
    }

    /// Real SwiftUI command state after a no-document launch (independent R4 regression).
    func testCollectionMenuEnablesAfterOpeningDocument() throws {
        let document = try makeDocument("notes/ReviewCollect.md")
        let healthURL = temporaryRoot.appendingPathComponent("collection-health.log")
        let pid = try launch(recents: [], language: "english", appleLanguages: ["en"], healthURL: healthURL)
        try waitForEntries([], pid: pid)
        XCTAssertTrue(Self.windows(pid: pid).isEmpty, "the scenario must start without a document")

        func collectionItem(openFile: Bool) throws -> (AXUIElement, AXUIElement) {
            let (bar, menu, _) = try locateOpenRecent(pid: pid)
            if openFile {
                NSRunningApplication(processIdentifier: pid)?.activate()
                AXUIElementSetMessagingTimeout(bar, 2)
                XCTAssertEqual(AXUIElementPerformAction(bar, kAXPressAction as CFString), .success)
            }
            return (menu, try XCTUnwrap(Self.children(of: menu).first { Self.title(of: $0) == "Collect Local Images…" }))
        }

        // As the existing menu harness documents, opening/canceling the menu
        // must be the final GUI action. Read only the closed tree at startup.
        let (_, initialItem) = try collectionItem(openFile: false)
        XCTAssertFalse(Self.isEnabled(initialItem))
        try open(document)
        try waitForEntries([document], pid: pid)
        let healthPath = healthURL.path
        let healthDeadline = Date().addingTimeInterval(5)
        var documentReady = false
        repeat {
            let health = (try? String(contentsOfFile: healthPath, encoding: .utf8)) ?? ""
            documentReady = LaunchHealthReporter.parse(health).contains { record in
                record.stage == "openURLs" && record.windows.contains { $0.isVisible && $0.title.contains("ReviewCollect") }
            }
            if documentReady { break }
            usleep(50_000)
        } while Date() < healthDeadline
        XCTAssertTrue(documentReady, "production launch health must observe the visible opened document")

        let (fileMenu, _) = try collectionItem(openFile: true)
        defer { AXUIElementPerformAction(fileMenu, kAXCancelAction as CFString) }
        let deadline = Date().addingTimeInterval(5)
        var enabled = false
        repeat {
            enabled = Self.isEnabled(try collectionItem(openFile: false).1)
            if enabled { break }
            usleep(50_000)
        } while Date() < deadline
        print("Collection menu: production documentReady=\(documentReady), AX windows=\(Self.windows(pid: pid).map(Self.title(of:))), recents=\(Self.storedNames()), collection enabled=\(enabled)")
        XCTAssertTrue(enabled, "Collect Local Images must enable after a document opens, without changing a setting or relaunching")
    }

    func testCollectionMenuFollowsTwoOpenDocumentsAndDisablesAfterLastClose() throws {
        let first = try makeDocument("notes/CollectFirst.md")
        let second = try makeDocument("notes/CollectSecond.md")
        let pid = try launch(recents: [], language: "english", appleLanguages: ["en"])
        try waitForEntries([], pid: pid)
        try waitForCollectionEnabled(false, pid: pid)
        try open(first)
        try waitForEntries([first], pid: pid)
        try waitForCollectionEnabled(true, pid: pid)
        try open(second)
        try waitForEntries([second, first], pid: pid)
        try open(first)
        try waitForEntries([first, second], pid: pid)
        try waitForCollectionEnabled(true, pid: pid)
        let close = try menuItem(commandCharacter: "W", pid: pid)
        XCTAssertEqual(AXUIElementPerformAction(close, kAXPressAction as CFString), .success)
        try waitForCollectionEnabled(true, pid: pid)
        // Wait for the first native close to settle before issuing another.
        usleep(300_000)
        XCTAssertEqual(AXUIElementPerformAction(try menuItem(commandCharacter: "W", pid: pid), kAXPressAction as CFString), .success)
        try waitForCollectionEnabled(false, pid: pid)
        try assertOpenedCollectionEnabled(false, pid: pid)
    }

    func testCollectionMenuDisablesWhenSettingsTakesFocus() throws {
        let document = try makeDocument("notes/CollectBehindSettings.md")
        let pid = try launch(recents: [], language: "english", appleLanguages: ["en"])
        try open(document)
        try waitForEntries([document], pid: pid)
        try waitForCollectionEnabled(true, pid: pid)
        NSRunningApplication(processIdentifier: pid)?.activate()
        let settings = try menuItem(commandCharacter: ",", pid: pid)
        AXUIElementSetMessagingTimeout(settings, 2)
        XCTAssertEqual(AXUIElementPerformAction(settings, kAXPressAction as CFString), .success)
        let settingsWindow = try waitForWindow(pid: pid) {
            Self.title(of: $0).contains("Settings") && Self.firstElement(ofRole: "AXPopUpButton", in: $0) != nil
        }
        let focusDeadline = Date().addingTimeInterval(5)
        var settingsHasFocus = false
        repeat {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as CFString, &value) == .success,
               let focused = Self.element(value) {
                settingsHasFocus = CFEqual(focused, settingsWindow)
            }
            if settingsHasFocus { break }
            usleep(50_000)
        } while Date() < focusDeadline
        XCTAssertTrue(settingsHasFocus, "the real Settings window must have keyboard focus")
        print("Collection Settings: focused=\(settingsHasFocus), title=\(Self.title(of: settingsWindow))")
        try waitForCollectionEnabled(false, pid: pid)
        try assertOpenedCollectionEnabled(false, pid: pid)
    }

    private func waitForCollectionEnabled(_ expected: Bool, pid: pid_t) throws {
        let deadline = Date().addingTimeInterval(5)
        repeat {
            let (_, menu, _) = try locateOpenRecent(pid: pid)
            if let item = Self.children(of: menu).first(where: { Self.title(of: $0) == "Collect Local Images…" }),
               Self.isEnabled(item) == expected { return }
            usleep(50_000)
        } while Date() < deadline
        XCTFail("Collect Local Images enabled state did not become \(expected)")
        throw GuardFailure("collection menu state did not converge")
    }

    private func assertOpenedCollectionEnabled(_ expected: Bool, pid: pid_t) throws {
        let (bar, menu, _) = try locateOpenRecent(pid: pid)
        NSRunningApplication(processIdentifier: pid)?.activate()
        XCTAssertEqual(AXUIElementPerformAction(bar, kAXPressAction as CFString), .success)
        defer { AXUIElementPerformAction(menu, kAXCancelAction as CFString) }
        try waitForCollectionEnabled(expected, pid: pid)
    }

    func testOpeningADocumentShowsInTheFileMenuWithoutRelaunching() throws {
        let seeded = try makeDocument("notes/Seeded.md")
        let opened = try makeDocument("notes/Opened.md")
        let pid = try launch(recents: [seeded])
        try waitForEntries([seeded], pid: pid)

        try open(opened)

        try waitForEntries([opened, seeded], pid: pid)
        try assertOpenedMenuShows([opened, seeded], pid: pid)
    }

    /// A title depends on the whole list: the second `Same.md` renames the first.
    func testACollidingNameRetitlesTheEntryAlreadyInTheMenu() throws {
        let seeded = try makeDocument("notes/Same.md")
        let opened = try makeDocument("other/Same.md")
        let pid = try launch(recents: [seeded])
        try waitForEntries([seeded], pid: pid)

        try open(opened)

        try waitForEntries([opened, seeded], pid: pid)
        try assertOpenedMenuShows([opened, seeded], pid: pid)
    }

    func testReopenClosedFileWorksAfterLastWindowAndClearsWithRecents() throws {
        let file = try makeDocument("notes/ReopenThis.md")
        let pid = try launch(recents: [], language: "english", appleLanguages: ["en"])
        try waitForEntries([], pid: pid)
        func reopen(enabled: Bool) throws -> AXUIElement {
            try wait("Reopen Closed File enabled=\(enabled)") {
                guard let item = try? menuItem(commandCharacter: "T", pid: pid,
                                               modifiers: Int(AXMenuItemModifiers.shift.rawValue)),
                      Self.title(of: item) == "Reopen Closed File",
                      Self.isEnabled(item) == enabled else { return nil }
                return item
            }
        }
        func close() throws {
            XCTAssertEqual(AXUIElementPerformAction(try menuItem(commandCharacter: "W", pid: pid),
                                                    kAXPressAction as CFString), .success)
            _ = try wait("last document window to close") { Self.windows(pid: pid).isEmpty ? true : nil }
        }
        _ = try reopen(enabled: false)
        try open(file)
        try waitForEntries([file], pid: pid)
        _ = try waitForWindow(pid: pid) { Self.title(of: $0).contains("ReopenThis") }
        try close()
        XCTAssertEqual(AXUIElementPerformAction(try reopen(enabled: true), kAXPressAction as CFString), .success)
        _ = try waitForWindow(pid: pid) { Self.title(of: $0).contains("ReopenThis") }
        _ = try reopen(enabled: false)
        try close()
        _ = try reopen(enabled: true)
        try pressClearMenu(pid: pid)
        _ = try reopen(enabled: false)
    }

    func testReopeningAnOpenDocumentMovesItToTheTop() throws {
        let first = try makeDocument("notes/First.md")
        let second = try makeDocument("notes/Second.md")
        let pid = try launch(recents: [])
        try open(first)
        try waitForEntries([first], pid: pid)
        try open(second)
        try waitForEntries([second, first], pid: pid)

        try open(first)

        try waitForEntries([first, second], pid: pid)
        try assertOpenedMenuShows([first, second], pid: pid)
    }

    /// A first save reaches the list through the document window, as an open
    /// does, and the cases above show the list reaching the menu. This runs
    /// in-process so that it can skip the save panel, which is OS UI that a
    /// shared desktop can take focus from.
    @MainActor
    func testFirstSaveReachesTheListTheMenuReads() throws {
        _ = NSApplication.shared
        let saved = temporaryRoot.appendingPathComponent("FirstSave.md")
        let appDelegate = MD2AppDelegate()
        let store = DocumentStore(saveLocationPicker: { _ in saved })
        let window = appDelegate.newDocument(store: store)
        defer {
            appDelegate.recentDocuments.remove(saved)
            // Let the opening animation finish before closing: tearing a window
            // down mid-animation crashes the next window-hosted suite (TODOS.md).
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            window.animationBehavior = .none
            window.close()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        }

        XCTAssertTrue(store.save(), "the first save must succeed for this to say anything about the list")
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.path))

        let deadline = Date().addingTimeInterval(5)
        while appDelegate.recentDocuments.urls.first?.lastPathComponent != saved.lastPathComponent, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(appDelegate.recentDocuments.entries.first?.title, saved.lastPathComponent)
    }

    func testClearMenuEmptiesTheFileMenuAndDisablesItself() throws {
        let seeded = try makeDocument("notes/Seeded.md")
        let pid = try launch(recents: [seeded])
        let menu = try waitForEntries([seeded], pid: pid)
        XCTAssertTrue(menu.isClearEnabled, "Clear Menu must be enabled while the list has entries")

        try pressClearMenu(pid: pid)

        let cleared = try waitForEntries([], pid: pid)
        XCTAssertFalse(cleared.isClearEnabled, "Clear Menu must disable itself once the list is empty")
        try assertOpenedMenuShows([], pid: pid)
    }

    func testEntriesOpenedAfterClearMenuStillAppear() throws {
        let seeded = try makeDocument("notes/Seeded.md")
        let opened = try makeDocument("notes/Opened.md")
        let pid = try launch(recents: [seeded])
        try waitForEntries([seeded], pid: pid)
        try pressClearMenu(pid: pid)
        try waitForEntries([], pid: pid)

        try open(opened)

        let menu = try waitForEntries([opened], pid: pid)
        XCTAssertTrue(menu.isClearEnabled, "Clear Menu must come back once the list has entries again")
        try assertOpenedMenuShows([opened], pid: pid)
    }

    func testSelectingAMissingFilePrunesOnlyThatEntry() throws {
        let kept = try makeDocument("notes/Kept.md")
        let missing = temporaryRoot.appendingPathComponent("notes/Missing.md")
        let pid = try launch(recents: [missing, kept])
        try waitForEntries([missing, kept], pid: pid)

        try pressEntry(titled: "Missing.md", pid: pid)
        try dismissAlert(pid: pid)

        try waitForEntries([kept], pid: pid)
        try assertOpenedMenuShows([kept], pid: pid)
    }

    /// The live list must not cost the menu its behavior: each row has to act on
    /// the document it shows, including after the rows swap places. Selecting an
    /// entry bumps it to the top, so a row still bound to its old document would
    /// leave the order unchanged.
    func testEntriesAddedDuringTheSessionActOnTheirOwnDocuments() throws {
        let first = try makeDocument("notes/First.md")
        let second = try makeDocument("notes/Second.md")
        let pid = try launch(recents: [])
        try open(first)
        try open(second)
        try waitForEntries([second, first], pid: pid)

        try pressEntry(titled: "First.md", pid: pid)
        try waitForEntries([first, second], pid: pid)

        try pressEntry(titled: "Second.md", pid: pid)
        try waitForEntries([second, first], pid: pid)
        try assertOpenedMenuShows([second, first], pid: pid)
    }

    // MARK: - Language

    /// Two update paths meet in one view: the titles come from `AppCommands`, like
    /// every other command's, and the list from the view's own observation. So a
    /// language change must re-title the submenu along with the other commands
    /// and leave the list live.
    func testLanguageChangeLeavesTheSubmenuLiveAndInStepWithOtherCommands() throws {
        let seeded = try makeDocument("notes/Seeded.md")
        let opened = try makeDocument("notes/Opened.md")
        let pid = try launch(recents: [seeded], language: "english", appleLanguages: ["en"])
        try waitForEntries([seeded], pid: pid)
        XCTAssertEqual(try readTitles(pid: pid).openRecent, "Open Recent", "the case must start in English")

        try chooseSimplifiedChinese(pid: pid)
        try dismissRestartPrompt(pid: pid)
        usleep(1_000_000)

        CFPreferencesAppSynchronize(Self.guardBundleIdentifier as CFString)
        XCTAssertEqual(
            CFPreferencesCopyAppValue("MD2.Language" as CFString, Self.guardBundleIdentifier as CFString) as? String,
            "zhHans",
            "without a real language change this case says nothing"
        )
        XCTAssertEqual(Self.title(of: try menuItem(commandCharacter: "N", pid: pid)), "新建")
        let titles = try readTitles(pid: pid)
        XCTAssertEqual(titles.openRecent, "打开最近使用的", "Open Recent left the other commands behind")
        XCTAssertEqual(titles.clearMenu, "清除菜单", "Clear Menu left the other commands behind")

        try open(opened)

        try waitForEntries([opened, seeded], pid: pid)
        try assertOpenedMenuShows([opened, seeded], pid: pid)
    }

    private func readTitles(pid: pid_t) throws -> (openRecent: String, clearMenu: String) {
        let (_, _, openRecent) = try locateOpenRecent(pid: pid)
        let clear = Self.children(of: openRecent).first.flatMap { Self.children(of: $0).last }
        return (Self.title(of: openRecent), clear.map(Self.title(of:)) ?? "")
    }

    /// Settings… is the app menu's ⌘, item. Language is the window's first picker,
    /// and its choices are follow-system, English, then Simplified Chinese.
    private func chooseSimplifiedChinese(pid: pid_t) throws {
        let settingsItem = try menuItem(commandCharacter: ",", pid: pid)
        AXUIElementSetMessagingTimeout(settingsItem, 1)
        AXUIElementPerformAction(settingsItem, kAXPressAction as CFString)

        let window = try waitForWindow(pid: pid) { Self.firstElement(ofRole: "AXPopUpButton", in: $0) != nil }
        let picker = try XCTUnwrap(Self.firstElement(ofRole: "AXPopUpButton", in: window))
        AXUIElementSetMessagingTimeout(picker, 2)
        AXUIElementPerformAction(picker, kAXPressAction as CFString)
        usleep(300_000)
        let choices = Self.children(of: picker).first.map(Self.children(of:)) ?? []
        guard choices.count == 3 else {
            throw GuardFailure("expected three language choices, found \(choices.map(Self.title(of:)))")
        }
        AXUIElementSetMessagingTimeout(choices[2], 1)
        AXUIElementPerformAction(choices[2], kAXPressAction as CFString)
    }

    /// The prompt's default button restarts the app, so this names "Later".
    private func dismissRestartPrompt(pid: pid_t) throws {
        func laterButton(in window: AXUIElement) -> AXUIElement? {
            Self.children(of: window).first { ["稍后", "Later"].contains(Self.title(of: $0)) }
        }
        let prompt = try waitForWindow(pid: pid) { laterButton(in: $0) != nil }
        let later = try XCTUnwrap(laterButton(in: prompt))
        AXUIElementSetMessagingTimeout(later, 1)
        AXUIElementPerformAction(later, kAXPressAction as CFString)
    }

    private func menuItem(commandCharacter character: String, pid: pid_t, modifiers: Int? = nil) throws -> AXUIElement {
        let appElement = AXUIElementCreateApplication(pid)
        var menuBarValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXMenuBarAttribute as CFString, &menuBarValue) == .success,
              let menuBar = Self.element(menuBarValue) else {
            throw GuardFailure("the app's menu bar is not readable through Accessibility")
        }
        for barItem in Self.children(of: menuBar) {
            for menu in Self.children(of: barItem) {
                if let item = Self.children(of: menu).first(where: { item in
                    guard Self.commandCharacter(of: item) == character else { return false }
                    guard let modifiers else { return true }
                    var value: CFTypeRef?
                    return AXUIElementCopyAttributeValue(item, kAXMenuItemCmdModifiersAttribute as CFString, &value) == .success
                        && (value as? NSNumber)?.intValue == modifiers
                }) {
                    return item
                }
            }
        }
        let qualifier = modifiers.map { " and AX modifiers \($0)" } ?? ""
        throw GuardFailure("no menu item with the ⌘\(character) key equivalent\(qualifier) was found")
    }

    // MARK: - Launching

    @discardableResult
    private func launch(
        recents: [URL],
        language: String? = nil,
        appleLanguages: [String]? = nil,
        healthURL: URL? = nil
    ) throws -> pid_t {
        var values: [String: Any] = [
            "MD2.RestoresWindowsOnLaunch": false,
            "MD2.OpensBlankDocumentOnLaunch": false,
            Self.recentsKey: recents.map(\.path)
        ]
        // Both or neither: a mismatch makes the app relaunch itself at startup.
        if let language, let appleLanguages {
            values["MD2.Language"] = language
            values["AppleLanguages"] = appleLanguages
        }
        let domain = UserDefaults(suiteName: Self.guardBundleIdentifier)!
        domain.setPersistentDomain(values, forName: Self.guardBundleIdentifier)
        domain.synchronize()

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = true
        var environment = Self.launchEnvironment
        if let healthURL { environment["MD2_HEALTH_FILE"] = healthURL.path }
        configuration.environment = environment

        let result = LaunchResult()
        let semaphore = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { app, error in
            result.app = app
            result.error = error
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + 30) == .success else {
            throw GuardFailure("the app bundle did not launch within 30s")
        }
        if result.error != nil { throw GuardFailure("fixture application launch was rejected") }
        let app = try XCTUnwrap(result.app, "the launch reported neither an app nor an error")
        let correctBundle = app.bundleURL?.resolvingSymlinksInPath() == appURL.resolvingSymlinksInPath()
        let correctBinary = app.executableURL?.resolvingSymlinksInPath()
            == appURL.appending(path: "Contents/MacOS/Markdown2").resolvingSymlinksInPath()
        let live = Self.isProcessAlive(app)
        print("MD2_NATIVE phase=launch bundleMatches=\(correctBundle) binaryMatches=\(correctBinary) live=\(live)")
        guard correctBundle, correctBinary, live else { throw GuardFailure("fixture application identity mismatch") }
        launchedApps.append(app)
        return app.processIdentifier
    }

    /// The Finder path: a document delivered to the running instance.
    private func open(_ url: URL) throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        configuration.environment = Self.launchEnvironment

        let result = LaunchResult()
        let semaphore = DispatchSemaphore(value: 0)
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration) { app, error in
            result.app = app
            result.error = error
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + 30) == .success else {
            throw GuardFailure("opening a document took longer than 30s")
        }
        if result.error != nil { throw GuardFailure("fixture document open was rejected") }
        let expected = try XCTUnwrap(launchedApps.last, "opening a document requires this test's launched app")
        let actual = try XCTUnwrap(result.app, "opening a document returned no app")
        guard actual.processIdentifier == expected.processIdentifier else {
            throw GuardFailure("fixture document open process did not match")
        }
    }

    private func makeDocument(_ relativePath: String) throws -> URL {
        let url = temporaryRoot.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "# \(url.lastPathComponent)\n".write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private static var launchEnvironment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["MARKDOWN2_DISABLE_APP_BUNDLE_BOOTSTRAP"] = "1"
        return environment
    }

    private static func appExecutableURL() throws -> URL {
        // …/Tests/MD2CoreTests/RecentDocumentsMenuGUITests.swift -> repo root
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        #if DEBUG
        let configuration = "debug"
        #else
        let configuration = "release"
        #endif
        let executable = repositoryRoot
            .appendingPathComponent(".build/\(configuration)/Markdown2")
            .resolvingSymlinksInPath()
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw GuardFailure("no built app executable for the fixture")
        }
        return executable
    }

    private static func isProcessAlive(_ app: NSRunningApplication) -> Bool {
        kill(app.processIdentifier, 0) == 0
    }

    // MARK: - Reading the File menu

    private struct OpenRecentMenu: Equatable {
        var titles: [String]
        var isClearEnabled: Bool
    }

    /// Waits until the submenu holds `urls` as the Dock menu would: the same
    /// model, in the same order, with the same titles.
    @discardableResult
    private func waitForEntries(
        _ urls: [URL],
        pid: pid_t,
        timeout: TimeInterval = 8,
        redacted: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> OpenRecentMenu {
        let expected = RecentDocumentsList.menuEntries(for: urls).map(\.title)
        let deadline = Date().addingTimeInterval(timeout)
        var menu = try readOpenRecent(pid: pid)
        while menu.titles != expected, Date() < deadline {
            usleep(100_000)
            menu = try readOpenRecent(pid: pid)
        }
        if redacted {
            guard menu.titles == expected else { throw GuardFailure("paste fixture recents did not match") }
            return menu
        }
        // The store tells a stale menu (store moved on) from a lost press (it did not).
        XCTAssertEqual(
            menu.titles,
            expected,
            "File ▸ Open Recent is not showing the live list; the store holds \(Self.storedNames())",
            file: file,
            line: line
        )
        return menu
    }

    /// Opens File ▸ Open Recent the way a user does and checks what it shows.
    /// This must be a case's last step: `kAXCancelAction` closes the menu without
    /// needing the app to be frontmost, but the next press after it can be lost.
    private func assertOpenedMenuShows(
        _ urls: [URL],
        pid: pid_t,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let expected = RecentDocumentsList.menuEntries(for: urls).map(\.title)
        let shown = try withOpenRecentOpen(pid: pid, closesMenu: true) { try Self.parse(submenu: $0) }
        XCTAssertEqual(shown.titles, expected, "the opened File ▸ Open Recent differs", file: file, line: line)
    }

    private func readOpenRecent(pid: pid_t) throws -> OpenRecentMenu {
        let (_, _, openRecent) = try locateOpenRecent(pid: pid)
        guard let submenu = Self.children(of: openRecent).first else {
            throw GuardFailure("Open Recent has no submenu")
        }
        return try Self.parse(submenu: submenu)
    }

    /// Entries, then (with entries) a separator, then Clear Menu last.
    private static func parse(submenu: AXUIElement) throws -> OpenRecentMenu {
        let items = children(of: submenu)
        guard let clear = items.last else {
            throw GuardFailure("Open Recent has no Clear Menu item")
        }
        return OpenRecentMenu(
            titles: items.dropLast().map(title(of:)).filter { !$0.isEmpty },
            isClearEnabled: isEnabled(clear)
        )
    }

    private static func storedNames() -> [String] {
        CFPreferencesAppSynchronize(guardBundleIdentifier as CFString)
        let value = CFPreferencesCopyAppValue(recentsKey as CFString, guardBundleIdentifier as CFString)
        return ((value as? [String]) ?? []).map { ($0 as NSString).lastPathComponent }
    }

    private func pressClearMenu(pid: pid_t) throws {
        try pressInOpenRecent(pid: pid) { items in items.last }
    }

    private func pressEntry(titled title: String, pid: pid_t) throws {
        try pressInOpenRecent(pid: pid) { items in
            items.first { Self.title(of: $0) == title }
        }
    }

    /// Presses an item with the menu open, as a click would. The press does not
    /// return to us until the action does, and a missing file's alert runs
    /// modally, so the call gets a short timeout rather than waiting that out.
    private func pressInOpenRecent(pid: pid_t, select: ([AXUIElement]) -> AXUIElement?) throws {
        let item = try withOpenRecentOpen(pid: pid, closesMenu: false) { submenu in
            guard let item = select(Self.children(of: submenu)) else {
                throw GuardFailure("the Open Recent item to press was not found")
            }
            return item
        }
        AXUIElementSetMessagingTimeout(item, 1)
        AXUIElementPerformAction(item, kAXPressAction as CFString)
    }

    private func withOpenRecentOpen<Result>(
        pid: pid_t,
        closesMenu: Bool,
        _ body: (AXUIElement) throws -> Result
    ) throws -> Result {
        NSRunningApplication(processIdentifier: pid)?.activate()
        let (barItem, fileMenu, openRecent) = try locateOpenRecent(pid: pid)
        AXUIElementSetMessagingTimeout(barItem, 2)
        AXUIElementPerformAction(barItem, kAXPressAction as CFString)
        usleep(200_000)
        AXUIElementSetMessagingTimeout(openRecent, 2)
        AXUIElementPerformAction(openRecent, kAXPressAction as CFString)
        usleep(200_000)
        guard let submenu = Self.children(of: openRecent).first else {
            throw GuardFailure("Open Recent has no submenu")
        }
        defer {
            if closesMenu { AXUIElementPerformAction(fileMenu, kAXCancelAction as CFString) }
        }
        return try body(submenu)
    }

    /// The File menu is the one holding ⌘O, and Open Recent directly follows
    /// that item; titles are localized ("文件" / "File").
    private func locateOpenRecent(pid: pid_t) throws -> (AXUIElement, AXUIElement, AXUIElement) {
        let appElement = AXUIElementCreateApplication(pid)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            var menuBarValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXMenuBarAttribute as CFString, &menuBarValue) == .success,
               let menuBar = Self.element(menuBarValue) {
                for barItem in Self.children(of: menuBar) {
                    for menu in Self.children(of: barItem) {
                        let items = Self.children(of: menu)
                        if let open = items.firstIndex(where: { Self.commandCharacter(of: $0) == "O" }),
                           items.index(after: open) < items.endIndex {
                            return (barItem, menu, items[items.index(after: open)])
                        }
                    }
                }
            }
            usleep(200_000)
        }
        throw GuardFailure("no File menu with a ⌘O item was found through Accessibility")
    }

    // MARK: - Driving the app

    private func wait<Value>(_ label: String, _ read: () -> Value?) throws -> Value {
        let deadline = Date().addingTimeInterval(5)
        repeat {
            if let value = read() { return value }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        } while Date() < deadline
        throw GuardFailure("timed out waiting for \(label)")
    }

    private static func stringAttribute(_ name: String, of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private func activateIfNeeded(pid: pid_t) -> Bool {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return true }
        NSRunningApplication(processIdentifier: pid)?.activate()
        return false
    }

    private func focusedAttribute(_ name: String, pid: pid_t) -> AXUIElement? {
        guard activateIfNeeded(pid: pid) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
            name as CFString, &value) == .success else { return nil }
        return Self.element(value)
    }

    private func focusEditor(_ source: AXUIElement, in window: AXUIElement, pid: pid_t,
                             strictActions: Bool = false) throws {
        _ = try wait("the isolated app to become frontmost") { self.activateIfNeeded(pid: pid) ? true : nil }
        let raised = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        if strictActions, raised != .success { throw GuardFailure("fixture source window raise failed") }
        XCTAssertEqual(raised, .success)
        let focused = AXUIElementSetAttributeValue(source, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if strictActions, focused != .success { throw GuardFailure("fixture source focus set failed") }
        XCTAssertEqual(focused, .success)
        _ = try wait("the source editor to gain keyboard focus") {
            self.focusedAttribute(kAXFocusedUIElementAttribute, pid: pid).flatMap { CFEqual($0, source) ? $0 : nil }
        }
    }

    private func menuBarItem(_ title: String, pid: pid_t) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
            kAXMenuBarAttribute as CFString, &value) == .success, let bar = Self.element(value) else { return nil }
        return Self.children(of: bar).first { Self.title(of: $0) == title }
    }

    // AppKit validates Undo/Redo when Edit opens. A foreground change cancels
    // tracking, and SwiftUI can replace the AX items on the next menu open.
    private func useMenu(
        _ menuTitle: String, _ selection: String? = nil, pid: pid_t,
        closeIn window: AXUIElement? = nil, fixture: MenuFixture? = nil,
        inspect: ((_ title: String, _ enabled: Bool) throws -> AXUIElement) throws -> Void = { _ in }
    ) throws {
        if let fixture, let select = fixture.pasteSelection, let selection {
            try usePasteMenu(menuTitle, selection, pid: pid, validateSelection: select, report: fixture.dispatchResult)
            return
        }
        var tracking = false
        var dispatched = false
        let clock = ContinuousClock()
        let closeDeadline = clock.now.advanced(by: .seconds(5))
        defer {
            if tracking, !dispatched, let entry = menuBarItem(menuTitle, pid: pid), let menu = Self.children(of: entry).first {
                AXUIElementPerformAction(menu, kAXCancelAction as CFString)
            }
        }

        func validatedItem(_ title: String, enabled: Bool) -> AXUIElement? {
            guard let entry = menuBarItem(menuTitle, pid: pid), let menu = Self.children(of: entry).first else { return nil }
            return Self.children(of: menu).first {
                let label = Self.title(of: $0)
                guard label == title || label.hasPrefix(title + " ") else { return false }
                var value: CFTypeRef?
                return AXUIElementCopyAttributeValue($0, kAXEnabledAttribute as CFString, &value) == .success
                    && value as? Bool == enabled
            }
        }

        func item(_ title: String, enabled: Bool, inspecting: Bool) throws -> AXUIElement {
            try wait("\(menuTitle) > \(title) enabled=\(enabled)") {
                guard self.activateIfNeeded(pid: pid) else {
                    tracking = false
                    return nil
                }
                if !tracking {
                    // SwiftUI publishes responder changes after AppKit moves focus.
                    // An AXPress can start tracking before this update and freeze
                    // the previous responder's items until the menu closes.
                    if inspecting, validatedItem(title, enabled: enabled) == nil { return nil }
                    guard let entry = self.menuBarItem(menuTitle, pid: pid),
                          AXUIElementPerformAction(entry, kAXPressAction as CFString) == .success else { return nil }
                    tracking = true
                }
                return validatedItem(title, enabled: enabled)
            }
        }

        try inspect { try item($0, enabled: $1, inspecting: true) }
        if let window {
            guard tracking, let entry = menuBarItem(menuTitle, pid: pid), let menu = Self.children(of: entry).first else {
                throw GuardFailure("tracking menu unavailable for fixture close")
            }
            let witness = MenuCloseWitness(menu)
            var observer: AXObserver?
            let created = AXObserverCreate(pid, { _, eventTarget, _, context in
                guard let context else { return }
                let witness = Unmanaged<MenuCloseWitness>.fromOpaque(context).takeUnretainedValue()
                if CFEqual(witness.menu, eventTarget) { witness.closed = true }
            }, &observer)
            guard created == .success, let observer else {
                throw GuardFailure("menu close observer: \(NativeReadiness.Status.ax(created).rawValue)")
            }
            let notification = kAXMenuClosedNotification as CFString
            let registered = AXObserverAddNotification(observer, menu, notification, Unmanaged.passUnretained(witness).toOpaque())
            guard registered == .success else {
                throw GuardFailure("menu close observation: \(NativeReadiness.Status.ax(registered).rawValue)")
            }
            let loop = CFRunLoopGetCurrent()
            let source = AXObserverGetRunLoopSource(observer)
            CFRunLoopAddSource(loop, source, .commonModes)
            defer {
                AXObserverRemoveNotification(observer, menu, notification)
                CFRunLoopRemoveSource(loop, source, .commonModes)
            }
            tracking = false // The explicit cancel below is the sole attempt.
            let cancel = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
            let app = AXUIElementCreateApplication(pid)
            let required: [NativeReadiness.Fact] = [.dispatch, .menuClosed, .focusedWindow, .frontmost]
            var sample = NativeReadiness(phase: .menuClose)
            repeat {
                sample = NativeReadiness(phase: .menuClose)
                sample.add(.dispatch, .ax(cancel))
                sample.add(.menuClosed, witness.closed)
                let (focusedWindow, status) = Self.readAXElement(kAXFocusedWindowAttribute, in: app)
                sample.add(.focusedWindow, status == .yes
                    ? .matching(focusedWindow.map { CFEqual($0, window) } == true) : status)
                sample.add(.frontmost, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)
                if sample.firstFailure(requiring: required) == nil, clock.now < closeDeadline { break }
                if cancel != .success { break }
                RunLoop.current.run(until: Date().addingTimeInterval(0.03))
            } while clock.now < closeDeadline
            sample.report(requiring: required)
            guard clock.now < closeDeadline, sample.firstFailure(requiring: required) == nil else {
                throw GuardFailure("edit menu did not close on the fixture before the next command")
            }
        }
        if let selection {
            let target = try item(selection, enabled: true, inspecting: false)
            try fixture?.beforeDispatch()
            let status = AXUIElementPerformAction(target, kAXPressAction as CFString)
            fixture?.dispatchResult(status)
            guard status == .success else {
                throw GuardFailure("could not press \(menuTitle) > \(selection)")
            }
            dispatched = true
        }
    }

    private func usePasteMenu(_ barTitle: String, _ title: String, pid: pid_t,
                              validateSelection: (AXUIElement?) throws -> NativeReadiness,
                              report: (AXError) -> Void) throws {
        let deadline = ContinuousClock.now + .seconds(5)
        let app = AXUIElementCreateApplication(pid)
        func barItem() throws -> AXUIElement {
            let (bar, status) = Self.readAXElement(kAXMenuBarAttribute, in: app)
            guard status == .yes, let bar else { throw GuardFailure("paste menu bar unavailable") }
            let items = Self.children(of: bar).filter { Self.title(of: $0) == barTitle }
            guard items.count == 1, let item = items.first else { throw GuardFailure("paste menu bar item ambiguous or absent") }
            return item
        }
        func currentMenu(_ item: AXUIElement) throws -> AXUIElement {
            let menus = Self.children(of: item).filter { Self.stringAttribute(kAXRoleAttribute, of: $0) == kAXMenuRole }
            guard menus.count == 1, let menu = menus.first else { throw GuardFailure("paste menu container ambiguous or absent") }
            return menu
        }
        func leaf(in menu: AXUIElement) throws -> AXUIElement? {
            let matches = Self.children(of: menu).filter { Self.title(of: $0) == title }
            guard matches.count < 2 else { throw GuardFailure("paste command is ambiguous") }
            guard let item = matches.first, Self.stringAttribute(kAXRoleAttribute, of: item) == kAXMenuItemRole,
                  Self.isEnabled(item) else { return nil }
            return item
        }
        var originalEntry: AXUIElement?
        repeat {
            _ = try validateSelection(nil)
            let entry = try barItem()
            if try leaf(in: currentMenu(entry)) != nil, .now < deadline {
                originalEntry = entry
                break
            }
            Self.yieldPaste()
        } while .now < deadline
        guard let entry = originalEntry else { throw GuardFailure("paste command never enabled before tracking") }
        _ = try validateSelection(nil)
        guard try CFEqual(barItem(), entry), .now < deadline else { throw GuardFailure("paste menu changed before opening") }
        let opened = AXUIElementPerformAction(entry, kAXPressAction as CFString)
        guard opened == .success else { report(opened); throw GuardFailure("paste menu open failed") }
        let openEntry = try barItem()
        let menu = try currentMenu(openEntry)
        var dispatched = false
        defer {
            if !dispatched, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
               let current = try? currentMenu(barItem()), CFEqual(current, menu) {
                AXUIElementPerformAction(menu, kAXCancelAction as CFString)
            }
        }
        guard let item = try leaf(in: menu) else { throw GuardFailure("tracked paste command unavailable") }
        var sample = try validateSelection(menu)
        let latestEntry = try barItem()
        let latestMenu = try currentMenu(latestEntry)
        guard CFEqual(openEntry, latestEntry), CFEqual(menu, latestMenu),
              let latest = try leaf(in: latestMenu), CFEqual(item, latest), .now < deadline else {
            throw GuardFailure("tracked paste command or menu changed")
        }
        // Even an AX error can mean delivery was attempted. Never press again.
        sample.add(.menuItem, true)
        var press = NativePasteDispatch()
        guard let status = press.press(sample, { AXUIElementPerformAction(latest, kAXPressAction as CFString) }) else {
            throw GuardFailure("paste command was not ready to dispatch")
        }
        report(status)
        dispatched = status == .success
        guard dispatched else { throw GuardFailure("paste command dispatch failed") }
    }

    private func dismissAlert(pid: pid_t) throws {
        let alert = try waitForWindow(pid: pid) { Self.defaultButton(of: $0) != nil }
        let button = try XCTUnwrap(Self.defaultButton(of: alert), "the alert has no default button")
        AXUIElementSetMessagingTimeout(button, 1)
        AXUIElementPerformAction(button, kAXPressAction as CFString)
        usleep(300_000)
    }

    private func waitForWindow(
        pid: pid_t,
        timeout: TimeInterval = 10,
        where matches: (AXUIElement) -> Bool
    ) throws -> AXUIElement {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let window = Self.windows(pid: pid).first(where: matches) { return window }
            usleep(200_000)
        }
        let (windows, status) = Self.readAXElements(kAXWindowsAttribute, in: AXUIElementCreateApplication(pid))
        throw GuardFailure("target window predicate timed out: read=\(status.rawValue) anyWindow=\(!windows.isEmpty)")
    }

    // MARK: - Accessibility

    private func waitForFixture<Value>(
        _ phase: NativeReadiness.Phase, requiring required: [NativeReadiness.Fact],
        _ read: (inout NativeReadiness) -> Value?
    ) throws -> Value {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        var last = NativeReadiness(phase: phase)
        repeat {
            var sample = NativeReadiness(phase: phase)
            let value = read(&sample)
            if let value, sample.firstFailure(requiring: required) == nil, clock.now < deadline {
                sample.report(requiring: required)
                return value
            }
            last = sample
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        } while clock.now < deadline
        last.report(requiring: required)
        throw GuardFailure("fixture readiness timed out in \(phase.rawValue)")
    }

    private static func readAXElements(_ key: String, in element: AXUIElement) -> ([AXUIElement], NativeReadiness.Status) {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, key as CFString, &value)
        guard status == .success else { return ([], .ax(status)) }
        guard let elements = value as? [AXUIElement] else { return ([], value == nil ? .no : .unavailable) }
        return (elements, .yes)
    }

    private static func readAXElement(_ key: String, in app: AXUIElement) -> (AXUIElement?, NativeReadiness.Status) {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(app, key as CFString, &value)
        guard status == .success else { return (nil, .ax(status)) }
        guard let element = Self.element(value) else { return (nil, value == nil ? .no : .unavailable) }
        return (element, .yes)
    }

    private static func fixtureDescendants(in element: AXUIElement, matching: (AXUIElement) -> Bool) -> [AXUIElement] {
        if matching(element) { return [element] }
        return children(of: element).flatMap { fixtureDescendants(in: $0, matching: matching) }
    }

    private static func fixtureSources(in window: AXUIElement) -> [AXUIElement] {
        fixtureDescendants(in: window) {
            stringAttribute(kAXRoleAttribute, of: $0) == kAXTextAreaRole
                && stringAttribute(kAXDescriptionAttribute, of: $0) == "Markdown Source"
        }
    }

    private static func windows(pid: pid_t) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            AXUIElementCreateApplication(pid),
            kAXWindowsAttribute as CFString,
            &value
        ) == .success, let windows = value as? [AXUIElement] else {
            return []
        }
        return windows
    }

    private static func defaultButton(of window: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXDefaultButtonAttribute as CFString, &value) == .success else {
            return nil
        }
        return element(value)
    }

    private static func firstElement(ofRole role: String, in root: AXUIElement) -> AXUIElement? {
        for child in children(of: root) {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &value) == .success,
               value as? String == role {
                return child
            }
            if let nested = firstElement(ofRole: role, in: child) { return nested }
        }
        return nil
    }

    private static func describe(_ window: AXUIElement) -> String {
        var role: CFTypeRef?
        var subrole: CFTypeRef?
        AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &role)
        AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subrole)
        return "\(role as? String ?? "?")/\(subrole as? String ?? "?") \"\(title(of: window))\" "
            + "children=\(children(of: window).count) defaultButton=\(defaultButton(of: window) != nil)"
    }

    private static func title(of element: AXUIElement) -> String {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &value) == .success else {
            return ""
        }
        return (value as? String) ?? ""
    }

    private static func isEnabled(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &value) == .success else {
            return false
        }
        return (value as? Bool) ?? false
    }

    private static func commandCharacter(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXMenuItemCmdCharAttribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
              let children = value as? [AXUIElement] else {
            return []
        }
        return children
    }

    private static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    // MARK: - Cleanup

    private static func removeGuardPreferences() -> Bool {
        UserDefaults(suiteName: guardBundleIdentifier)?.removePersistentDomain(forName: guardBundleIdentifier)
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(guardBundleIdentifier).plist")
        try? FileManager.default.removeItem(at: plist)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(guardBundleIdentifier)
        try? FileManager.default.removeItem(at: support)
        return !FileManager.default.fileExists(atPath: plist.path)
            && !FileManager.default.fileExists(atPath: support.path)
    }
}

private struct MenuFixture {
    let beforeDispatch: () throws -> Void
    let dispatchResult: (AXError) -> Void
    var pasteSelection: ((AXUIElement?) throws -> NativeReadiness)? = nil
}

private final class MenuCloseWitness {
    let menu: AXUIElement
    var closed = false
    init(_ menu: AXUIElement) { self.menu = menu }

    func observe(pid: pid_t, _ interact: (MenuCloseWitness) throws -> Void) throws {
        var observer: AXObserver?
        let created = AXObserverCreate(pid, { _, element, _, context in
            guard let context else { return }
            let witness = Unmanaged<MenuCloseWitness>.fromOpaque(context).takeUnretainedValue()
            if CFEqual(witness.menu, element) { witness.closed = true }
        }, &observer)
        guard created == .success, let observer else {
            throw GuardFailure("fixture menu close observer: \(NativeReadiness.Status.ax(created).rawValue)")
        }
        let notification = kAXMenuClosedNotification as CFString
        let registered = AXObserverAddNotification(observer, menu, notification, Unmanaged.passUnretained(self).toOpaque())
        guard registered == .success else {
            throw GuardFailure("fixture menu close registration: \(NativeReadiness.Status.ax(registered).rawValue)")
        }
        let loop = CFRunLoopGetCurrent()
        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(loop, source, .commonModes)
        defer {
            AXObserverRemoveNotification(observer, menu, notification)
            CFRunLoopRemoveSource(loop, source, .commonModes)
        }
        try interact(self)
    }
}

private final class LaunchResult: @unchecked Sendable {
    private let lock = NSLock()
    private var storedApp: NSRunningApplication?
    private var storedError: Error?

    var app: NSRunningApplication? {
        get { lock.withLock { storedApp } }
        set { lock.withLock { storedApp = newValue } }
    }

    var error: Error? {
        get { lock.withLock { storedError } }
        set { lock.withLock { storedError = newValue } }
    }
}

private struct GuardFailure: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
