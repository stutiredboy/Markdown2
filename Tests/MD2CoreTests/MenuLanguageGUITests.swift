import AppKit
import ApplicationServices
import Carbon.HIToolbox
import XCTest

@testable import MD2App

/// Guards the app's own menu commands against keeping their old language after a
/// language change.
///
/// Plain `swift test` skips this suite and CI's `gui-tests` job runs it; run it
/// locally with `MD2_RUN_GUI_TESTS=1 swift test --filter MenuLanguageGUITests`.
///
/// Like `SettingsWindowPresentationGUITests` it launches a real app bundle under
/// its own bundle identifier, so it never reads or writes the developer's
/// settings. Three things about the evidence:
///
/// - The language change is a real one, made through the Settings picker. Writing
///   the preference from outside would prove nothing about the running app.
/// - Waiting reads the closed menu. A read makes AppKit ask the menu to update,
///   so it sees what an open would show, and it needs no focus, which someone
///   using the machine can take away mid-run. Only a case's last step opens one.
/// - Accessibility still answers while the screen is locked, where windows report
///   the wrong role, so these cases need an unlocked session.
final class MenuLanguageGUITests: XCTestCase {
    private static let guardBundleIdentifier = "dev.codex.md2.menu-language-guard"

    private var temporaryRoot: URL!
    private var appURL: URL!
    private var launchedApps: [NSRunningApplication] = []

    override func setUpWithError() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
            "Set MD2_RUN_GUI_TESTS=1 to run this menu GUI test."
        )
        try XCTSkipUnless(
            AXIsProcessTrusted(),
            "This suite reads another process's menu bar, which needs Accessibility trust for the "
                + "test runner. Grant it to the process running `swift test` (System Settings ▸ "
                + "Privacy & Security ▸ Accessibility, add your terminal), then run with "
                + "MD2_RUN_GUI_TESTS=1. This suite does not silently pass without trust."
        )

        Self.removeGuardPreferences()
        temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MenuLanguageGUITests-\(UUID().uuidString)", isDirectory: true)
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
        }
        launchedApps = []

        if let temporaryRoot {
            try? FileManager.default.removeItem(at: temporaryRoot)
        }
        Self.removeGuardPreferences()
    }

    // MARK: - Titles

    func testLanguageChangeRetitlesTheCommandsWithoutARelaunch() throws {
        let pid = try launch()
        let english = try waitForCommandTitles(.english, pid: pid)
        try waitForReadingWidth(.comfortable, language: .english, pid: pid)
        try selectReadingWidth(.narrow, language: .english, pid: pid)
        try selectReadingWidth(.wide, language: .english, pid: pid)

        try changeLanguage(toChoice: 2, pid: pid)

        let chinese = try waitForCommandTitles(.zhHans, pid: pid)
        XCTAssertEqual(
            Self.commandShortcuts(in: chinese, language: .zhHans),
            Self.commandShortcuts(in: english, language: .english),
            "re-titling must leave every command's shortcut as it was"
        )

        try closeSettings(pid: pid)
        try waitForCommandTitles(.zhHans, pid: pid)
        try waitForReadingWidth(.wide, language: .zhHans, pid: pid)
        try selectReadingWidth(.full, language: .zhHans, pid: pid)
        try selectReadingWidth(.comfortable, language: .zhHans, pid: pid)
        try assertOpenedFileMenuShowsCommands(.zhHans, pid: pid)
    }

    /// Settings comes back through its own command, itself a menu item, and the
    /// tree has to stay live once the window that made the first change is gone.
    func testLanguageChangesBackAfterSettingsIsClosedAndReopened() throws {
        let pid = try launch()
        try waitForCommandTitles(.english, pid: pid)
        try changeLanguage(toChoice: 2, pid: pid)
        try waitForCommandTitles(.zhHans, pid: pid)
        try closeSettings(pid: pid)

        try changeLanguage(toChoice: 1, pid: pid)

        try waitForCommandTitles(.english, pid: pid)
    }

    @discardableResult
    private func waitForReadingWidth(
        _ width: ReadingWidth? = nil, language: AppLanguage, pid: pid_t
    ) throws -> [AXUIElement] {
        let zoomIn = L10n.text(.zoomIn, language: language)
        let title = L10n.text(.readingWidth, language: language)
        let expected = ReadingWidth.allCases.map { L10n.text($0.label, language: language) }
        let label = width.map { L10n.text($0.label, language: language) }
        let deadline = Date().addingTimeInterval(5)
        var titles: [String] = []
        var marked: [String] = []
        repeat {
            // SwiftUI can replace the submenu between reading its title and
            // its children. Check all labels and the mark on the same snapshot.
            let menus = Self.children(of: try menuBar(pid: pid)).flatMap(Self.children(of:))
            if let view = menus.first(where: { Self.children(of: $0).contains { Self.title(of: $0) == zoomIn } }),
               let submenu = Self.children(of: view).first(where: { Self.title(of: $0) == title }) {
                let items = Self.children(of: submenu).flatMap(Self.children(of:)).filter { !Self.title(of: $0).isEmpty }
                titles = items.map(Self.title(of:))
                marked = items.filter { Self.stringValue(kAXMenuItemMarkCharAttribute, of: $0)?.isEmpty == false }
                    .map(Self.title(of:))
                let matchesMark = label.map { marked == [$0] } ?? true
                if titles == expected, matchesMark { return items }
            }
            usleep(100_000)
        } while Date() < deadline
        throw GuardFailure("Expected \(title) items \(expected) with mark \(label ?? "unspecified"), saw \(titles) with marks \(marked)")
    }

    private func selectReadingWidth(_ width: ReadingWidth, language: AppLanguage, pid: pid_t) throws {
        let label = L10n.text(width.label, language: language)
        let items = try waitForReadingWidth(language: language, pid: pid)
        let item = try XCTUnwrap(items.first { Self.title(of: $0) == label })
        AXUIElementSetMessagingTimeout(item, 2)
        XCTAssertEqual(AXUIElementPerformAction(item, kAXPressAction as CFString), .success)
        try waitForReadingWidth(width, language: language, pid: pid)

        let deadline = Date().addingTimeInterval(5)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: Self.guardBundleIdentifier))
        var savedWidth: ReadingWidth?
        repeat {
            if let data = defaults.data(forKey: "MD2.Typography") {
                savedWidth = try JSONDecoder().decode(TypographySettings.self, from: data).readingWidth
                if savedWidth == width { return }
            }
            usleep(100_000)
        } while Date() < deadline
        XCTAssertEqual(savedWidth, width, "selecting \(label) did not write the shared typography setting")
    }

    /// Exercises the File menu in the running app. CI runs once before and
    /// again after installing Pandoc, with the expected discovery result set.
    @MainActor
    func testExportMenuInvokesWordAndEPUBConversion() throws {
        let pandocAvailable = PandocConverter.isAvailable()
        if let expected = ProcessInfo.processInfo.environment["MD2_EXPECT_PANDOC"] {
            XCTAssertEqual(pandocAvailable ? "1" : "0", expected)
        }
        let source = temporaryRoot.appendingPathComponent("Conversion fixture.md")
        let markdown = "# Conversion fixture\n\nConverting from the File menu.\n"
        try markdown.write(to: source, atomically: true, encoding: .utf8)
        let pid = try launch(arguments: [source.path])
        try waitForWindow(pid: pid, description: "the conversion source") { window in
            Self.firstElement(ofRole: "AXTextArea", in: window)
                .flatMap { Self.stringValue(kAXValueAttribute, of: $0) } == markdown
        }

        for format in ["DOCX", "EPUB"] {
            if pandocAvailable {
                let destination = source.deletingPathExtension().appendingPathExtension(format.lowercased())
                let existing = Data("Existing destination".utf8)
                try existing.write(to: destination)
                try pressExport(format, pid: pid)
                let panel = try exportPanel(format, pid: pid)
                try pressButton("Cancel", in: panel)
                try waitForExportDialogToClose(pid: pid) { Self.title(of: $0) == Self.exportPanelTitle(format) }
                XCTAssertEqual(try Data(contentsOf: destination), existing)

                try pressExport(format, pid: pid)
                let savePanel = try exportPanel(format, pid: pid)
                try pressButton("Save", in: savePanel)
                try pressButton("Replace", in: savePanel)
                try dismissExportAlert(
                    String(format: L10n.text(.alertExternalFormatExported, language: .english),
                           destination.lastPathComponent),
                    detail: L10n.text(.alertExternalFormatNetworkBoundary, language: .english),
                    pid: pid
                )
                let bytes = try Data(contentsOf: destination)
                XCTAssertEqual(bytes.prefix(4), Data([0x50, 0x4B, 0x03, 0x04]))
            } else {
                try pressExport(format, pid: pid)
                try dismissExportAlert(
                    String(format: L10n.text(.alertPandocRequired, language: .english), format),
                    detail: L10n.text(.alertPandocRequiredDetail, language: .english),
                    pid: pid
                )
            }
        }
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), markdown)
    }

    private func pressExport(_ format: String, pid: pid_t) throws {
        let (_, fileMenu) = try locateFileMenu(pid: pid)
        let title = L10n.text(.exportTo, language: .english)
        let export = try XCTUnwrap(Self.children(of: fileMenu).first { Self.title(of: $0) == title })
        let menu = try XCTUnwrap(Self.children(of: export).first { Self.role(of: $0) == kAXMenuRole as String })
        let items = Self.children(of: menu)
        XCTAssertEqual(items.map(Self.title(of:)).filter { !$0.isEmpty }, ["PDF", "HTML", "DOCX", "EPUB"])
        let item = try XCTUnwrap(items.first { Self.title(of: $0) == format })
        // Selecting a modal save panel can outlive the Accessibility call.
        // The caller waits for the exact panel or alert that proves dispatch.
        AXUIElementSetMessagingTimeout(item, 1)
        let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
        XCTAssertTrue(result == .success || result == .cannotComplete, "Export \(format): \(result)")
    }

    private func exportPanel(_ format: String, pid: pid_t) throws -> AXUIElement {
        let notice = L10n.text(.conversionDestinationNotice, language: .english)
        return try waitForWindow(pid: pid, description: "the \(format) destination panel with its conversion limits") {
            Self.title(of: $0) == Self.exportPanelTitle(format)
                && Self.showsStaticText(notice, in: $0)
        }
    }

    private static func exportPanelTitle(_ format: String) -> String {
        String(format: L10n.text(.conversionDestinationTitle, language: .english), format)
    }

    private func dismissExportAlert(_ title: String, detail: String, pid: pid_t) throws {
        func alertShowsTitle(_ window: AXUIElement) -> Bool {
            Self.title(of: window) == title || Self.showsStaticText(title, in: window)
        }
        let alert = try waitForWindow(pid: pid, description: "the alert titled \(title) with guidance") {
            alertShowsTitle($0) && Self.showsStaticText(detail, in: $0)
        }
        try pressButton(L10n.text(.ok, language: .english), in: alert)
        try waitForExportDialogToClose(pid: pid, matching: alertShowsTitle)
    }

    private static func showsStaticText(_ text: String, in window: AXUIElement) -> Bool {
        firstElement(in: window) {
            role(of: $0) == kAXStaticTextRole as String
                && [title(of: $0), stringValue(kAXValueAttribute, of: $0)].contains(text)
        } != nil
    }

    private func waitForExportDialogToClose(
        pid: pid_t,
        matching: (AXUIElement) -> Bool
    ) throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if !Self.windows(pid: pid).contains(where: matching) { return }
            usleep(100_000)
        }
        throw GuardFailure("the export dialog remained visible after dismissal")
    }

    private func pressButton(_ title: String, in window: AXUIElement) throws {
        func enabledButton() -> AXUIElement? {
            Self.firstElement(in: window) {
                guard Self.role(of: $0) == kAXButtonRole as String, Self.title(of: $0) == title else { return false }
                var value: CFTypeRef?
                return AXUIElementCopyAttributeValue($0, kAXEnabledAttribute as CFString, &value) == .success
                    && (value as? Bool) == true
            }
        }
        let deadline = Date().addingTimeInterval(5)
        var enabled = enabledButton()
        while enabled == nil, Date() < deadline {
            usleep(100_000)
            enabled = enabledButton()
        }
        let button = try XCTUnwrap(enabled, "the enabled \(title) button in \(Self.title(of: window))")
        AXUIElementSetMessagingTimeout(button, 1)
        // A modal button may disappear before AppKit acknowledges AXPress.
        // Each caller verifies the actual transition after activating it.
        AXUIElementPerformAction(button, kAXPressAction as CFString)
    }

    /// New titles must not cost a command its action. These run the document
    /// paths that every kind of command takes: New, then Find, Mode and Paragraph.
    func testCommandsStillActAfterALanguageChange() throws {
        let pid = try launch()
        try changeLanguage(toChoice: 2, pid: pid)
        try waitForCommandTitles(.zhHans, pid: pid)
        try closeSettings(pid: pid)

        try press(.new, in: .zhHans, pid: pid)
        let document = try waitForWindow(pid: pid) { Self.firstElement(ofRole: "AXTextArea", in: $0) != nil }
        XCTAssertNil(Self.firstElement(ofRole: "AXTextField", in: document), "the find bar must start closed")
        let source = try XCTUnwrap(Self.firstElement(ofRole: "AXTextArea", in: document))
        let original = try XCTUnwrap(Self.stringValue(kAXValueAttribute, of: source))
        let target = NSRange(try XCTUnwrap(original.range(of: "Start writing in Markdown."),
                                          "the starter paragraph is the explicit format target"), in: original)
        var selection = CFRange(location: target.location, length: target.length)
        let selectedRange = try XCTUnwrap(AXValueCreate(.cfRange, &selection))
        XCTAssertEqual(AXUIElementSetAttributeValue(source, kAXSelectedTextRangeAttribute as CFString, selectedRange), .success)

        try press(.find, in: .zhHans, pid: pid)
        try waitForWindow(pid: pid, description: "the Find bar") { Self.firstElement(ofRole: "AXTextField", in: $0) != nil }

        try press(.read, in: .zhHans, pid: pid)
        try waitForWindow(pid: pid, description: "the Markdown preview") { Self.firstElement(ofRole: "AXWebArea", in: $0) != nil }

        // Read formatting first reveals its source target without editing it.
        // The localized command still acts, but only a second invocation in the
        // focused editor may mutate the now-visible selection.
        try press(.formatHeading1, in: .zhHans, pid: pid)
        let revealed = try waitForWindow(pid: pid) { Self.firstElement(ofRole: "AXTextArea", in: $0) != nil }
        let editor = try XCTUnwrap(Self.firstElement(ofRole: "AXTextArea", in: revealed))
        XCTAssertEqual(Self.stringValue(kAXValueAttribute, of: editor), original, "the first Read-mode command must preserve source")
        XCTAssertFalse(Self.title(of: revealed).hasSuffix(" *"), "revealing the target must not dirty the document")

        NSRunningApplication(processIdentifier: pid)?.activate()
        XCTAssertEqual(AXUIElementSetAttributeValue(editor, kAXFocusedAttribute as CFString, kCFBooleanTrue), .success)
        try waitForSourceFocus(editor, pid: pid)
        var rangeValue: CFTypeRef?
        XCTAssertEqual(AXUIElementCopyAttributeValue(editor, kAXSelectedTextRangeAttribute as CFString, &rangeValue), .success)
        let retainedRange = try XCTUnwrap(rangeValue)
        guard CFGetTypeID(retainedRange) == AXValueGetTypeID() else {
            throw GuardFailure("the source selection is not an Accessibility range")
        }
        var retainedSelection = CFRange(location: 0, length: 0)
        XCTAssertTrue(AXValueGetValue(retainedRange as! AXValue, .cfRange, &retainedSelection))
        XCTAssertEqual(retainedSelection.location, target.location)
        XCTAssertEqual(retainedSelection.length, target.length)

        try waitForRevealedSource(editor, selection: selectedRange, target: target)
        try press(.formatHeading1, in: .zhHans, pid: pid)
        let expected = (original as NSString).replacingCharacters(in: target, with: "# Start writing in Markdown.")
        try waitForWindow(pid: pid, description: "the second command's exact formatted source") { window in
            guard let editor = Self.firstElement(ofRole: "AXTextArea", in: window) else { return false }
            return Self.title(of: window).hasSuffix(" *") && Self.stringValue(kAXValueAttribute, of: editor) == expected
        }

        // Undo is AppKit-owned and keeps its launch language; locate its key
        // equivalent so this also proves the edit entered native undo history.
        try pressNativeUndo(pid: pid)
        try waitForWindow(pid: pid, description: "native Undo restoring the original source") { window in
            guard let editor = Self.firstElement(ofRole: "AXTextArea", in: window) else { return false }
            return Self.stringValue(kAXValueAttribute, of: editor) == original
        }
        try waitForCommandTitles(.zhHans, pid: pid)
    }

    private func waitForSourceFocus(_ editor: AXUIElement, pid: pid_t) throws {
        let app = AXUIElementCreateApplication(pid)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            var focused: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
               let focused, CFEqual(focused, editor) { return }
            usleep(100_000)
        }
        throw GuardFailure("the revealed source editor did not receive keyboard focus")
    }

    private func waitForRevealedSource(_ editor: AXUIElement, selection: AXValue, target: NSRange) throws {
        var settable = DarwinBoolean(true)
        XCTAssertEqual(AXUIElementIsAttributeSettable(editor, kAXElementBusyAttribute as CFString, &settable), .success)
        XCTAssertFalse(settable.boolValue, "assistive technology must not be able to bypass the source-target reveal")
        let deadline = Date().addingTimeInterval(5)
        var lastState = "no Accessibility response"
        while Date() < deadline {
            var busyValue: CFTypeRef?
            let busyStatus = AXUIElementCopyAttributeValue(editor, kAXElementBusyAttribute as CFString, &busyValue)
            var visibleValue: CFTypeRef?
            let visibleStatus = AXUIElementCopyAttributeValue(editor, kAXVisibleCharacterRangeAttribute as CFString, &visibleValue)
            var boundsValue: CFTypeRef?
            let boundsStatus = AXUIElementCopyParameterizedAttributeValue(editor,
                kAXBoundsForRangeParameterizedAttribute as CFString, selection, &boundsValue)
            var visible = CFRange(location: 0, length: 0)
            var bounds = CGRect.zero
            let hasVisibleRange = visibleStatus == .success && visibleValue.map {
                CFGetTypeID($0) == AXValueGetTypeID() && AXValueGetValue($0 as! AXValue, .cfRange, &visible)
            } == true
            let hasBounds = boundsStatus == .success && boundsValue.map {
                CFGetTypeID($0) == AXValueGetTypeID() && AXValueGetValue($0 as! AXValue, .cgRect, &bounds)
            } == true
            let viewport = Self.scrollViewport(containing: editor)
            lastState = "busy=\(String(describing: busyValue)) (\(busyStatus.rawValue)), visible=\(visible) (\(visibleStatus.rawValue)), bounds=\(bounds) (\(boundsStatus.rawValue)), viewport=\(String(describing: viewport))"
            // Focus and AXTextArea existence are not readiness: a native editor
            // can have both while the source-target reveal is still settling.
            if busyStatus == .success, busyValue as? Bool == false,
               hasVisibleRange, visible.location <= target.location,
               visible.location + visible.length >= NSMaxRange(target),
               hasBounds, !bounds.isEmpty, !bounds.isInfinite, !bounds.isNull,
               let viewport, viewport.intersects(bounds) {
                return
            }
            usleep(100_000)
        }
        throw GuardFailure("the retained source target did not become ready and visible: \(lastState)")
    }

    private static func scrollViewport(containing editor: AXUIElement) -> CGRect? {
        var ancestor = editor
        for _ in 0..<8 {
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(ancestor, kAXParentAttribute as CFString, &parent) == .success,
                  let next = element(parent) else { return nil }
            ancestor = next
            guard role(of: ancestor) == "AXScrollArea" else { continue }
            var positionValue: CFTypeRef?
            var sizeValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(ancestor, kAXPositionAttribute as CFString, &positionValue) == .success,
                  AXUIElementCopyAttributeValue(ancestor, kAXSizeAttribute as CFString, &sizeValue) == .success,
                  let positionValue, CFGetTypeID(positionValue) == AXValueGetTypeID(),
                  let sizeValue, CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
            var position = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
                  AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
            return CGRect(origin: position, size: size)
        }
        return nil
    }

    private func pressNativeUndo(pid: pid_t) throws {
        for barItem in Self.children(of: try menuBar(pid: pid)) {
            for menu in Self.children(of: barItem) {
                guard let undo = Self.children(of: menu).first(where: {
                    Self.commandCharacter(of: $0) == "Z"
                        && Self.intValue(kAXMenuItemCmdModifiersAttribute, of: $0) == 0
                }) else { continue }
                func isEnabled() -> Bool {
                    var value: CFTypeRef?
                    return AXUIElementCopyAttributeValue(undo, kAXEnabledAttribute as CFString, &value) == .success
                        && (value as? Bool) == true
                }
                // Native Undo validates against the responder chain when its
                // menu opens. Pressing a stale disabled AX item reports success
                // without performing the action.
                NSRunningApplication(processIdentifier: pid)?.activate()
                XCTAssertEqual(AXUIElementPerformAction(barItem, kAXPressAction as CFString), .success)
                let deadline = Date().addingTimeInterval(5)
                while !isEnabled(), Date() < deadline { usleep(100_000) }
                guard isEnabled() else { throw GuardFailure("native Undo is disabled after opening its menu") }
                XCTAssertEqual(AXUIElementPerformAction(undo, kAXPressAction as CFString), .success)
                return
            }
        }
        throw GuardFailure("no unshifted Command-Z Undo item was found")
    }

    // MARK: - Shortcuts

    func testFocusModeFunctionKeyAndMenuActIndependentlyOfTypewriterScrolling() throws {
        let pid = try launch()
        try waitForCommandTitles(.english, pid: pid)
        try press(.new, in: .english, pid: pid)
        try waitForWindow(pid: pid) { Self.firstElement(ofRole: "AXTextArea", in: $0) != nil }
        func waitForFocus(_ checked: Bool) throws -> AXUIElement {
            let deadline = Date().addingTimeInterval(5)
            repeat {
                let items = Self.children(of: try menuBar(pid: pid))
                    .flatMap(Self.children(of:)).flatMap(Self.children(of:))
                if let item = items.first(where: { Self.title(of: $0) == "Focus Mode" }),
                   (Self.stringValue(kAXMenuItemMarkCharAttribute, of: item)?.isEmpty == false) == checked {
                    return item
                }
                usleep(100_000)
            } while Date() < deadline
            throw GuardFailure("Focus Mode did not reach checked=\(checked)")
        }
        _ = try waitForFocus(false)
        for down in [true, false] {
            let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_F8), keyDown: down))
            event.flags = .maskSecondaryFn
            event.postToPid(pid)
        }
        let item = try waitForFocus(true)
        try waitForTypewriterScrolling(checked: false, language: .english, pid: pid)
        XCTAssertEqual(AXUIElementPerformAction(item, kAXPressAction as CFString), .success)
        _ = try waitForFocus(false)
    }

    func testTypewriterScrollingIsANativeCheckedCommandInBothLanguages() throws {
        let pid = try launch()
        try waitForCommandTitles(.english, pid: pid)
        try press(.new, in: .english, pid: pid)
        try waitForWindow(pid: pid) { Self.firstElement(ofRole: "AXTextArea", in: $0) != nil }
        try waitForTypewriterScrolling(checked: false, language: .english, pid: pid)
        try toggleTypewriterScrolling(language: .english, pid: pid)
        try waitForTypewriterScrolling(checked: true, language: .english, pid: pid)

        try changeLanguage(toChoice: 2, pid: pid)
        try waitForCommandTitles(.zhHans, pid: pid)
        try closeSettings(pid: pid)
        try press(.read, in: .zhHans, pid: pid)
        try waitForWindow(pid: pid, description: "the Markdown preview") { Self.firstElement(ofRole: "AXWebArea", in: $0) != nil }
        try waitForTypewriterScrolling(checked: true, language: .zhHans, pid: pid)
        try toggleTypewriterScrolling(language: .zhHans, pid: pid)
        try waitForTypewriterScrolling(checked: false, language: .zhHans, pid: pid)
    }

    private func typewriterScrollingItem(language: AppLanguage, pid: pid_t) throws -> AXUIElement {
        let mode = L10n.text(.mode, language: language)
        let title = L10n.text(.typewriterScrolling, language: language)
        let bar = try menuBar(pid: pid)
        let modeMenu = try XCTUnwrap(Self.children(of: bar).first { Self.title(of: $0) == mode })
        let item = try XCTUnwrap(Self.children(of: modeMenu).flatMap(Self.children(of:))
            .first { Self.title(of: $0) == title }, "Mode has no localized typewriter command")
        XCTAssertEqual(Self.role(of: item), "AXMenuItem")
        XCTAssertTrue(Self.commandCharacter(of: item)?.isEmpty ?? true, "the menu item must not reserve a shortcut")
        return item
    }

    private func toggleTypewriterScrolling(language: AppLanguage, pid: pid_t) throws {
        let item = try typewriterScrollingItem(language: language, pid: pid)
        AXUIElementSetMessagingTimeout(item, 2)
        XCTAssertEqual(AXUIElementPerformAction(item, kAXPressAction as CFString), .success)
    }

    private func waitForTypewriterScrolling(checked: Bool, language: AppLanguage, pid: pid_t) throws {
        let deadline = Date().addingTimeInterval(5)
        var mark: String?
        repeat {
            let item = try typewriterScrollingItem(language: language, pid: pid)
            mark = Self.stringValue(kAXMenuItemMarkCharAttribute, of: item)
            if (mark?.isEmpty == false) == checked { return }
            usleep(100_000)
        } while Date() < deadline
        XCTFail("Mode menu checkmark was \(String(describing: mark)); expected checked=\(checked)")
    }

    /// Mode shortcuts reach the menu through the same observation as the titles.
    func testResettingModeShortcutsUpdatesTheModeMenuWithoutARelaunch() throws {
        let custom = ModeShortcutConfiguration(
            edit: .command("7"),
            preview: .command("8"),
            sideBySide: .command("9")
        )
        XCTAssertTrue(ModeShortcutValidator.isValidConfiguration(custom), "the app would discard this configuration")
        let pid = try launch(values: ["MD2.ModeShortcuts": try JSONEncoder().encode(custom)])
        try waitForModeShortcuts(["7", "8", "9"], pid: pid)

        let window = try settingsWindow(pid: pid)
        try pressButton(L10n.text(.writingAndReading, language: .english), in: window)
        try pressSettingsButton(L10n.text(.resetModeShortcuts, language: .english), pid: pid)

        try waitForModeShortcuts(["1", "2", "3"], pid: pid)
    }

    func testCustomMarginEditingReportsClampingAndPageNumberSpace() throws {
        // This page leaves 77.89 pt for content until the footer is enabled.
        let profile = ExportProfile(margins: .custom(top: 375, left: 320, bottom: 375, right: 10))
        let pid = try launch(values: ["MD2.ExportProfile": try JSONEncoder().encode(profile)])
        let window = try settingsWindow(pid: pid)
        func text(_ key: L10nKey) -> String { L10n.text(key, language: .english) }
        try pressButton(text(.exportSettings), in: window)
        let label = String(format: text(.marginFieldLabel), text(.marginRight))
        func field(in window: AXUIElement) -> AXUIElement? {
            Self.firstElement(in: window) {
                Self.role(of: $0) == "AXTextField" && Self.stringValue(kAXDescriptionAttribute, of: $0) == label
            }
        }
        try waitForWindow(pid: pid) { field(in: $0) != nil }
        let checkbox = try XCTUnwrap(Self.firstElement(in: window) { Self.role(of: $0) == "AXCheckBox" })
        XCTAssertEqual(AXUIElementPerformAction(checkbox, kAXPressAction as CFString), .success)
        let warning = text(.reduceMargins)
        try waitForWindow(pid: pid) { Self.showsStaticText(warning, in: $0) }
        XCTAssertEqual(AXUIElementPerformAction(checkbox, kAXPressAction as CFString), .success)
        try waitForWindow(pid: pid) { field(in: $0) != nil && !Self.showsStaticText(warning, in: $0) }
        let right = try XCTUnwrap(field(in: window))
        XCTAssertEqual(AXUIElementSetAttributeValue(right, kAXFocusedAttribute as CFString, kCFBooleanTrue), .success)
        func key(_ code: Int, flags: CGEventFlags = []) throws {
            for down in [true, false] {
                let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down))
                event.flags = flags
                event.postToPid(pid)
            }
        }
        try key(kVK_ANSI_A, flags: .maskCommand)
        for code in [kVK_ANSI_3, kVK_ANSI_2, kVK_ANSI_0] { try key(code) }
        let applied = 203.28.formatted()
        let notice = String(format: text(.marginAdjusted), applied)
        try waitForWindow(pid: pid, description: notice) { Self.showsStaticText(notice, in: $0) }
        try key(kVK_Tab)
        try waitForWindow(pid: pid, description: "the adjusted right margin") {
            field(in: $0).flatMap { Self.stringValue(kAXValueAttribute, of: $0) } == applied
                && !Self.showsStaticText(notice, in: $0)
        }
    }

    func testSettingsTabsCancelRecordingAndLabelCustomMarginsInChinese() throws {
        let profile = ExportProfile(margins: .custom(top: 12, left: 18, bottom: 24, right: 30),
                                    showsPageNumbers: true)
        let pid = try launch(values: [
            "MD2.Language": "zhHans", "AppleLanguages": ["zh-Hans"],
            "MD2.ExportProfile": try JSONEncoder().encode(profile)
        ])
        let window = try settingsWindow(pid: pid)
        func text(_ key: L10nKey) -> String { L10n.text(key, language: .zhHans) }
        func show(_ tab: L10nKey, expecting label: L10nKey) throws {
            try pressButton(text(tab), in: window)
            try waitForWindow(pid: pid, description: text(tab)) {
                Self.title(of: $0) == text(.settingsTitle) && Self.showsStaticText(text(label), in: $0)
            }
        }
        let editShortcut = String(format: text(.modeShortcutLabel), text(.write))
        func waitForShortcut(_ value: String) throws {
            try waitForWindow(pid: pid, description: "\(editShortcut) = \(value)") { window in
                Self.firstElement(in: window) {
                    Self.role(of: $0) == "AXButton" && Self.stringValue(kAXDescriptionAttribute, of: $0) == editShortcut
                        && Self.stringValue(kAXValueAttribute, of: $0) == value
                } != nil
            }
        }

        try show(.writingAndReading, expecting: .modeShortcuts)
        let original = ModeShortcutConfiguration.default[.write].displayString
        try waitForShortcut(original)
        try pressSettingsButton(editShortcut, pid: pid)
        try waitForShortcut(text(.recordingShortcut))
        try pressSettingsButton(editShortcut, pid: pid)
        try waitForShortcut(original)
        try pressSettingsButton(editShortcut, pid: pid)
        try waitForShortcut(text(.recordingShortcut))
        for down in [true, false] {
            let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Escape), keyDown: down))
            event.flags = []
            event.postToPid(pid)
        }
        try waitForShortcut(original)
        XCTAssertTrue(Self.showsStaticText(text(.shortcutRecordingCancelled), in: window))
        XCTAssertFalse(Self.showsStaticText(text(.shortcutMalformed), in: window))
        try pressSettingsButton(editShortcut, pid: pid)
        try waitForShortcut(text(.recordingShortcut))
        try show(.markdownAndAcademic, expecting: .numberAllEquations)
        try show(.writingAndReading, expecting: .modeShortcuts)
        try waitForShortcut(original)

        try show(.exportSettings, expecting: .pageNumberPosition)
        for side in [L10nKey.marginTop, .marginLeft, .marginBottom, .marginRight] {
            let label = String(format: text(.marginFieldLabel), text(side))
            XCTAssertNotNil(Self.firstElement(in: window) {
                Self.role(of: $0) == "AXTextField" && Self.stringValue(kAXDescriptionAttribute, of: $0) == label
            }, label)
        }
        try show(.general, expecting: .attachmentFolder)
    }

    private func waitForModeShortcuts(
        _ expected: [String],
        pid: pid_t,
        timeout: TimeInterval = 8,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        func read() throws -> [String] {
            let entries = try readMenuBar(pid: pid).flatMap(\.flattened)
            return [L10nKey.write, .read, .sideBySide].map { key in
                let title = L10n.text(key, language: .english)
                return entries.first { $0.title == title && $0.commandCharacter != nil }?.commandCharacter ?? "none"
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        var shown = try read()
        while shown != expected, Date() < deadline {
            usleep(200_000)
            shown = try read()
        }
        XCTAssertEqual(shown, expected, "the Mode menu is not showing the configured shortcuts", file: file, line: line)
    }

    private func pressSettingsButton(_ title: String, pid: pid_t) throws {
        func findButton(in window: AXUIElement) -> AXUIElement? {
            Self.firstElement(in: window) { element in
                Self.role(of: element) == "AXButton"
                    && [Self.title(of: element), Self.stringValue(kAXDescriptionAttribute, of: element)].contains(title)
            }
        }
        let window = try waitForWindow(pid: pid, description: "the \(title) button in Settings") {
            Self.isSettingsWindow($0) && findButton(in: $0) != nil
        }
        let button = try XCTUnwrap(findButton(in: window))
        AXUIElementSetMessagingTimeout(button, 2)
        XCTAssertEqual(AXUIElementPerformAction(button, kAXPressAction as CFString), .success)
    }

    // MARK: - Launching

    @discardableResult
    private func launch(values extraValues: [String: Any] = [:], arguments: [String] = []) throws -> pid_t {
        // Language and AppleLanguages together: a mismatch makes the app relaunch
        // itself at startup.
        var values: [String: Any] = [
            "MD2.RestoresWindowsOnLaunch": false,
            "MD2.OpensBlankDocumentOnLaunch": false,
            "MD2.Language": "english",
            "AppleLanguages": ["en"]
        ]
        values.merge(extraValues) { _, new in new }
        let domain = UserDefaults(suiteName: Self.guardBundleIdentifier)!
        domain.setPersistentDomain(values, forName: Self.guardBundleIdentifier)
        domain.synchronize()

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = true
        configuration.arguments = arguments
        configuration.environment = Self.launchEnvironment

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
        if let error = result.error { throw error }
        let app = try XCTUnwrap(result.app, "the launch reported neither an app nor an error")
        launchedApps.append(app)
        return app.processIdentifier
    }

    private static var launchEnvironment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["MARKDOWN2_DISABLE_APP_BUNDLE_BOOTSTRAP"] = "1"
        return environment
    }

    private static func appExecutableURL() throws -> URL {
        // …/Tests/MD2CoreTests/MenuLanguageGUITests.swift -> repo root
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
            throw GuardFailure(
                "no built app executable at \(executable.path); build the app before running this suite"
            )
        }
        return executable
    }

    private static func isProcessAlive(_ app: NSRunningApplication) -> Bool {
        kill(app.processIdentifier, 0) == 0
    }

    // MARK: - Reading the menu bar

    /// The command titles the app owns. The standard AppKit items around them
    /// (Undo, Copy, Minimize, the File and Edit menus' own titles, …) are built at
    /// launch from the process localization and still need the relaunch.
    private static var commandKeys: [L10nKey] {
        [
            .new, .open, .openRecent, .reopenClosed, .clearMenu, .save, .exportTo, .close, .print,
            .formatMenu, .paragraphMenu,
            .zoomIn, .zoomOut, .resetZoom, .readingWidth,
            .mode, .write, .read, .sideBySide, .typewriterScrolling, .focusMode,
            .find, .findReplace, .findNext, .findPrevious
        ] + ReadingWidth.allCases.map(\.label) + MarkdownFormatCommand.items.map(\.title)
    }

    private struct MenuEntry: Equatable {
        var title: String
        var commandCharacter: String?
        var modifiers: Int?
        var children: [MenuEntry]

        var flattened: [MenuEntry] { [self] + children.flatMap(\.flattened) }
    }

    /// Every bar item but the Apple menu, whose system items are slow to read.
    private func readMenuBar(pid: pid_t) throws -> [MenuEntry] {
        Self.children(of: try menuBar(pid: pid)).dropFirst().map(Self.entry(for:))
    }

    private static func entry(for item: AXUIElement) -> MenuEntry {
        MenuEntry(
            title: title(of: item),
            commandCharacter: stringValue(kAXMenuItemCmdCharAttribute, of: item),
            modifiers: intValue(kAXMenuItemCmdModifiersAttribute, of: item),
            children: children(of: item).flatMap { menu in children(of: menu).map(entry(for:)) }
        )
    }

    private static func missingTitles(_ language: AppLanguage, in bar: [MenuEntry]) -> [String] {
        let shown = Set(bar.flatMap(\.flattened).map(\.title))
        return commandKeys.map { L10n.text($0, language: language) }.filter { !shown.contains($0) }
    }

    /// Each command's shortcuts, keyed so that two languages compare. Only
    /// commands that have one count: "Edit" is also the Edit menu's own title.
    private static func commandShortcuts(in bar: [MenuEntry], language: AppLanguage) -> [String: [String]] {
        let entries = bar.flatMap(\.flattened)
        var shortcuts: [String: [String]] = [:]
        for key in commandKeys {
            let title = L10n.text(key, language: language)
            shortcuts["\(key)"] = entries
                .filter { $0.title == title }
                .compactMap { entry in entry.commandCharacter.map { "\($0)/\(entry.modifiers ?? -1)" } }
                .sorted()
        }
        return shortcuts
    }

    @discardableResult
    private func waitForCommandTitles(
        _ language: AppLanguage,
        pid: pid_t,
        timeout: TimeInterval = 8,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> [MenuEntry] {
        let deadline = Date().addingTimeInterval(timeout)
        var bar = try readMenuBar(pid: pid)
        while !Self.missingTitles(language, in: bar).isEmpty, Date() < deadline {
            usleep(200_000)
            bar = try readMenuBar(pid: pid)
        }
        XCTAssertEqual(
            Self.missingTitles(language, in: bar),
            [],
            "these \(language) command titles are not in the menu bar, which shows \(bar.map(\.title))",
            file: file,
            line: line
        )
        return bar
    }

    /// Opens the File menu and checks what it holds. This must be a case's last
    /// step: `kAXCancelAction` closes the menu without needing the app to be
    /// frontmost, but the next press after it can be lost.
    private func assertOpenedFileMenuShowsCommands(
        _ language: AppLanguage,
        pid: pid_t,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        NSRunningApplication(processIdentifier: pid)?.activate()
        let (barItem, fileMenu) = try locateFileMenu(pid: pid)
        AXUIElementSetMessagingTimeout(barItem, 2)
        AXUIElementPerformAction(barItem, kAXPressAction as CFString)
        usleep(300_000)
        defer { AXUIElementPerformAction(fileMenu, kAXCancelAction as CFString) }
        let shown = Self.children(of: fileMenu).map(Self.title(of:))
        for key in [L10nKey.new, .open, .openRecent, .reopenClosed, .save, .exportTo, .close, .print] {
            XCTAssertTrue(
                shown.contains(L10n.text(key, language: language)),
                "the opened File menu lacks the \(language) title for \(key); it shows \(shown)",
                file: file,
                line: line
            )
        }
    }

    /// The File menu is the one holding ⌘O; titles are localized ("文件" / "File").
    private func locateFileMenu(pid: pid_t) throws -> (AXUIElement, AXUIElement) {
        for barItem in Self.children(of: try menuBar(pid: pid)) {
            for menu in Self.children(of: barItem)
            where Self.children(of: menu).contains(where: { Self.commandCharacter(of: $0) == "O" }) {
                return (barItem, menu)
            }
        }
        throw GuardFailure("no File menu with a ⌘O item was found through Accessibility")
    }

    private func menuBar(pid: pid_t) throws -> AXUIElement {
        let appElement = AXUIElementCreateApplication(pid)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXMenuBarAttribute as CFString, &value) == .success,
               let menuBar = Self.element(value) {
                return menuBar
            }
            usleep(200_000)
        }
        throw GuardFailure("the app's menu bar is not readable through Accessibility")
    }

    /// The command has to hold a shortcut: "编辑" is also a standard menu's title
    /// once the app has relaunched in Chinese, and "Edit" is one in English.
    private func press(_ key: L10nKey, in language: AppLanguage, pid: pid_t) throws {
        let title = L10n.text(key, language: language)
        let deadline = Date().addingTimeInterval(8)
        var lastStatus = "not present"
        repeat {
            let items = Self.children(of: try menuBar(pid: pid)).dropFirst()
                .flatMap(Self.children(of:)).flatMap(Self.children(of:))
            if let item = items.first(where: { Self.title(of: $0) == title && Self.commandCharacter(of: $0) != nil }) {
                var enabled: CFTypeRef?
                let status = AXUIElementCopyAttributeValue(item, kAXEnabledAttribute as CFString, &enabled)
                if status == .success, enabled as? Bool == true {
                    AXUIElementSetMessagingTimeout(item, 2)
                    let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
                    guard result == .success else {
                        throw GuardFailure("pressing the enabled \(title) command failed with AX error \(result.rawValue)")
                    }
                    return
                }
                lastStatus = status == .success ? "disabled" : "AXEnabled error \(status.rawValue)"
            }
            usleep(100_000)
        } while Date() < deadline
        throw GuardFailure("the \(title) command did not become enabled; last state: \(lastStatus)")
    }

    private func menuItem(commandCharacter character: String, pid: pid_t) throws -> AXUIElement {
        for barItem in Self.children(of: try menuBar(pid: pid)) {
            for menu in Self.children(of: barItem) {
                if let item = Self.children(of: menu).first(where: { Self.commandCharacter(of: $0) == character }) {
                    return item
                }
            }
        }
        throw GuardFailure("no menu item with the ⌘\(character) key equivalent was found")
    }

    // MARK: - Driving Settings

    /// Settings… is the app menu's ⌘, item. Language is the window's first picker,
    /// and its choices are follow-system, English, then Simplified Chinese.
    private func changeLanguage(toChoice choice: Int, pid: pid_t) throws {
        let window = try settingsWindow(pid: pid)
        let picker = try XCTUnwrap(Self.firstElement(ofRole: "AXPopUpButton", in: window))
        AXUIElementSetMessagingTimeout(picker, 2)
        NSRunningApplication(processIdentifier: pid)?.activate()
        AXUIElementPerformAction(picker, kAXPressAction as CFString)
        var choices: [AXUIElement] = []
        let deadline = Date().addingTimeInterval(5)
        while choices.count != 3, Date() < deadline {
            usleep(100_000)
            choices = Self.children(of: picker).first.map(Self.children(of:)) ?? []
        }
        guard choices.count == 3 else {
            throw GuardFailure("expected three language choices, found \(choices.map(Self.title(of:)))")
        }
        AXUIElementSetMessagingTimeout(choices[choice], 1)
        AXUIElementPerformAction(choices[choice], kAXPressAction as CFString)
        try dismissRestartPrompt(pid: pid)
    }

    private func settingsWindow(pid: pid_t) throws -> AXUIElement {
        func isSettings(_ window: AXUIElement) -> Bool {
            Self.isSettingsWindow(window) && Self.firstElement(ofRole: "AXPopUpButton", in: window) != nil
        }
        if let window = Self.windows(pid: pid).first(where: isSettings) { return window }
        let settingsItem = try menuItem(commandCharacter: ",", pid: pid)
        AXUIElementSetMessagingTimeout(settingsItem, 1)
        AXUIElementPerformAction(settingsItem, kAXPressAction as CFString)
        return try waitForWindow(pid: pid, description: "the Settings window", where: isSettings)
    }

    private static func isSettingsWindow(_ window: AXUIElement) -> Bool {
        // AppKit can expose the document's line-number toolbar menu as a
        // popup as well. Identify the Settings window before finding its picker.
        let title = Self.title(of: window)
        return [AppLanguage.english, .zhHans].contains { title == L10n.text(.settingsTitle, language: $0) }
    }

    /// The prompt's default button restarts the app, so this names "Later". Its
    /// title follows the language the app has just changed to.
    private func dismissRestartPrompt(pid: pid_t) throws {
        func laterButton(in window: AXUIElement) -> AXUIElement? {
            Self.children(of: window).first { ["稍后", "Later"].contains(Self.title(of: $0)) }
        }
        let prompt = try waitForWindow(pid: pid) { laterButton(in: $0) != nil }
        let later = try XCTUnwrap(laterButton(in: prompt))
        AXUIElementSetMessagingTimeout(later, 1)
        AXUIElementPerformAction(later, kAXPressAction as CFString)
    }

    private func closeSettings(pid: pid_t) throws {
        let window = try settingsWindow(pid: pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &value) == .success,
              let closeButton = Self.element(value) else {
            throw GuardFailure("the Settings window has no close button")
        }
        AXUIElementPerformAction(closeButton, kAXPressAction as CFString)
        let deadline = Date().addingTimeInterval(5)
        while Self.windows(pid: pid).contains(where: Self.isSettingsWindow),
              Date() < deadline {
            usleep(100_000)
        }
    }

    @discardableResult
    private func waitForWindow(
        pid: pid_t,
        timeout: TimeInterval = 10,
        description: String = "the expected window",
        where matches: (AXUIElement) -> Bool
    ) throws -> AXUIElement {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let window = Self.windows(pid: pid).first(where: matches) { return window }
            usleep(200_000)
        }
        let seen = Self.windows(pid: pid).map { window in
            let source = Self.firstElement(ofRole: "AXTextArea", in: window)
                .flatMap { Self.stringValue(kAXValueAttribute, of: $0) }
            return "\(Self.title(of: window)); source: \(String(reflecting: source))"
        }
        throw GuardFailure("\(description) did not appear within \(timeout)s; windows: \(seen)")
    }

    // MARK: - Accessibility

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

    private static func firstElement(ofRole role: String, in root: AXUIElement) -> AXUIElement? {
        firstElement(in: root) { Self.role(of: $0) == role }
    }

    private static func firstElement(in root: AXUIElement, where matches: (AXUIElement) -> Bool) -> AXUIElement? {
        // During a native hierarchy transition AX can repeat an ancestor in
        // its children. Preserve depth-first order without recursing forever
        // (the old walker exhausted 32,561 stack frames in a Settings lookup).
        var pending = Array(children(of: root).reversed())
        var visited = [root]
        while let child = pending.popLast() {
            guard !visited.contains(where: { CFEqual($0, child) }) else { continue }
            guard visited.count < 4_096 else {
                XCTFail("Accessibility search exceeded 4096 distinct nodes while looking below role \(role(of: root) ?? "unknown")")
                return nil
            }
            visited.append(child)
            if matches(child) { return child }
            pending.append(contentsOf: children(of: child).reversed())
        }
        return nil
    }

    private static func role(of element: AXUIElement) -> String? {
        stringValue(kAXRoleAttribute, of: element)
    }

    private static func title(of element: AXUIElement) -> String {
        stringValue(kAXTitleAttribute, of: element) ?? ""
    }

    private static func commandCharacter(of element: AXUIElement) -> String? {
        stringValue(kAXMenuItemCmdCharAttribute, of: element)
    }

    private static func stringValue(_ attribute: String, of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func intValue(_ attribute: String, of element: AXUIElement) -> Int? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? Int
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

    private static func removeGuardPreferences() {
        UserDefaults(suiteName: guardBundleIdentifier)?.removePersistentDomain(forName: guardBundleIdentifier)
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(guardBundleIdentifier).plist")
        try? FileManager.default.removeItem(at: plist)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(guardBundleIdentifier)
        try? FileManager.default.removeItem(at: support)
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
