import AppKit
import SwiftUI
import XCTest
@testable import MD2App
@testable import MD2Core

/// Real window / first-responder coverage. Run with MD2_RUN_GUI_TESTS=1.
final class MarkdownEditingGUITests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
                          "Set MD2_RUN_GUI_TESTS=1 to run Markdown editing GUI tests.")
    }

    @MainActor
    func testParagraphShortcutsUseOneUndoAndRespectMarkedText() throws {
        let original = "一🙂\n二"
        let harness = try EditingWindow(original)
        defer { harness.close() }
        let editor = harness.editor
        for (key, code, expected) in [
            ("r", UInt16(15), "> 一🙂\n> 二"),
            ("o", 31, "1. 一🙂\n2. 二"),
            ("u", 32, "- 一🙂\n- 二"),
            ("x", 7, "- [ ] 一🙂\n- [ ] 二")
        ] {
            editor.setSelectedRange(NSRange(location: 0, length: original.utf16.count))
            XCTAssertTrue(editor.performKeyEquivalent(with: harness.key(key, code: code, flags: [.command, .option])))
            harness.spin()
            XCTAssertEqual(harness.store.text, expected)
            harness.store.undoManager.undo()
            harness.spin()
            XCTAssertEqual(harness.store.text, original)
            XCTAssertFalse(harness.store.undoManager.canUndo)
        }
        editor.setSelectedRange(NSRange(location: original.utf16.count, length: 0))
        editor.setMarkedText("san", selectedRange: NSRange(location: 3, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        harness.store.requestFormat(.paragraph(.quote))
        XCTAssertNil(harness.store.formatCommand)
        XCTAssertFalse(editor.performMarkdownAction(.paragraph(.taskList)))
        XCTAssertEqual(editor.string, original + "san")
        XCTAssertEqual(harness.store.text, original)
    }

    @MainActor
    func testReturnSoftReturnTabAndUndoReachTheDocument() throws {
        let harness = try EditingWindow("- first\n- second")
        defer { harness.close() }
        let editor = harness.editor
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        harness.spin()
        XCTAssertEqual(harness.store.text, "- first\n  - second")
        editor.doCommand(by: #selector(NSResponder.insertBacktab(_:)))
        harness.spin()
        XCTAssertEqual(harness.store.text, "- first\n- second")
        editor.interpretKeyEvents([harness.key("\r", code: 36, flags: .shift)])
        harness.spin()
        XCTAssertEqual(harness.store.text, "- first\n- second\n  ")
        harness.store.undoManager.undo()
        harness.spin()
        XCTAssertEqual(harness.store.text, "- first\n- second")
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        editor.interpretKeyEvents([harness.key("\r", code: 36)])
        harness.spin()
        XCTAssertEqual(harness.store.text, "- first\n- second\n- ")
        XCTAssertTrue(harness.store.isDirty)
        harness.store.undoManager.undo()
        harness.spin()
        XCTAssertEqual(harness.store.text, "- first\n- second")
        harness.store.undoManager.redo()
        harness.spin()
        XCTAssertEqual(harness.store.text, "- first\n- second\n- ")
    }

    @MainActor
    func testPairingSkippingDeletionAndPasteUseNativeUndo() throws {
        let harness = try EditingWindow("")
        defer { harness.close() }
        let editor = harness.editor
        editor.insertText("(", replacementRange: NSRange(location: NSNotFound, length: 0))
        harness.spin()
        XCTAssertEqual(harness.store.text, "()")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 1, length: 0))
        editor.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
        harness.spin()
        XCTAssertEqual(harness.store.text, "")
        harness.store.undoManager.undo()
        harness.spin()
        XCTAssertEqual(harness.store.text, "()")
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        editor.insertText(")", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(harness.store.text, "()")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 0))

        try NativeTestClipboard.run(#function) { scope, live in
            try scope.replace(with: ClipboardRecipe.appKit(live, allowing: NativeTestClipboard.textTypes) {
                $0.setString("[", forType: .string)
            })
            _ = try scope.consume {
                editor.paste(nil)
                harness.spin()
                return harness.store.text
            } verify: { actual in
                XCTAssertEqual(actual, "()[", "a one-character paste must not create a pair")
                return actual == "()["
            }

            let linkHarness = try EditingWindow("selected label")
            defer { linkHarness.close() }
            try scope.replace(with: ClipboardRecipe.appKit(live, allowing: NativeTestClipboard.textTypes) {
                $0.setString("https://example.com", forType: .string)
            })
            linkHarness.editor.setSelectedRange(NSRange(location: 0, length: linkHarness.editor.string.utf16.count))
            _ = try scope.consume {
                linkHarness.editor.paste(nil)
                linkHarness.spin()
                return linkHarness.store.text
            } verify: { actual in
                XCTAssertEqual(actual, "[selected label](https://example.com)")
                return actual == "[selected label](https://example.com)"
            }

            let prefix = "正文🙂 "
            let suffix = " 结尾"
            let composingHarness = try EditingWindow(prefix + suffix)
            defer { composingHarness.close() }
            let composingEditor = composingHarness.editor
            composingEditor.setMarkedText("nihao", selectedRange: NSRange(location: 0, length: 2),
                                          replacementRange: NSRange(location: prefix.utf16.count, length: 0))
            XCTAssertTrue(composingEditor.hasMarkedText())
            XCTAssertEqual(composingEditor.selectedRange(), NSRange(location: prefix.utf16.count, length: 2))
            _ = try scope.consume {
                composingEditor.paste(nil)
                composingHarness.spin()
                return (composingEditor.hasMarkedText(), composingHarness.store.text)
            } verify: { result in
                let (hasMarkedText, actual) = result
                let expected = prefix + "nihaohttps://example.com" + suffix
                XCTAssertFalse(hasMarkedText)
                XCTAssertEqual(actual, expected, "native paste commits the marked text and pastes the URL as text")
                return !hasMarkedText && actual == expected
            }
        }
    }

    @MainActor
    func testLinkShortcutAndMenuUseTheClipboardDestination() throws {
        let label = "中文🙂e\u{301}"
        let harness = try EditingWindow(label)
        defer { harness.close() }
        let editor = harness.editor
        editor.linkClipboardText = { "https://example.com/?literal=&copy;" }
        editor.setSelectedRange(NSRange(location: 0, length: label.utf16.count))
        XCTAssertTrue(editor.performKeyEquivalent(with: harness.key("k", code: 40, flags: .command)))
        harness.spin()
        let expected = "[\(label)](https://example.com/?literal=&amp;copy;)"
        XCTAssertEqual(harness.store.text, expected)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 1, length: label.utf16.count))
        XCTAssertTrue(harness.store.isDirty)
        harness.store.undoManager.undo()
        harness.spin()
        XCTAssertEqual(harness.store.text, label)
        editor.setSelectedRange(NSRange(location: 0, length: label.utf16.count))
        harness.store.requestFormat(.link)
        harness.spin()
        XCTAssertEqual(harness.store.text, expected, "the menu command must use the same link input")
        harness.store.undoManager.undo()
        harness.spin()
        XCTAssertEqual(harness.store.text, label)
    }

    @MainActor
    func testNormalizationOnlyBindingUpdateReachesEditorBeforeFurtherTyping() throws {
        for startsDecomposed in [false, true] {
            let original = startsDecomposed ? "before e\u{301}" : "before \u{e9}"
            let updated = startsDecomposed ? "before \u{e9}" : "before e\u{301}"
            let harness = try EditingWindow(original)
            defer { harness.close() }
            let editor = harness.editor
            XCTAssertEqual(Array(editor.string.utf16), Array(original.utf16))
            // An external model change must reach the actual representable,
            // even though Swift String equality treats both forms as equal.
            harness.store.text = updated
            harness.spin(until: { editor.string.utf16.elementsEqual(updated.utf16) })
            XCTAssertEqual(Array(editor.string.utf16), Array(updated.utf16))
            XCTAssertEqual(Array(harness.store.text.utf16), Array(updated.utf16))
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            // The native committed-text entry point must publish the updated
            // bytes, not bring the previous normalization back into the model.
            editor.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
            harness.spin()
            XCTAssertEqual(Array(editor.string.utf16), Array((updated + "x").utf16))
            XCTAssertEqual(Array(harness.store.text.utf16), Array((updated + "x").utf16))
        }
    }

    @MainActor
    func testOnlyTrackedClosersSkipOrDeleteAsPairs() throws {
        let literal = try EditingWindow("foo()")
        defer { literal.close() }
        literal.editor.setSelectedRange(NSRange(location: 4, length: 0))
        literal.editor.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
        literal.spin()
        XCTAssertEqual(literal.store.text, "foo)")
        literal.editor.setSelectedRange(NSRange(location: 3, length: 0))
        literal.editor.insertText(")", replacementRange: NSRange(location: NSNotFound, length: 0))
        literal.spin()
        XCTAssertEqual(literal.store.text, "foo))")

        let automatic = try EditingWindow("")
        defer { automatic.close() }
        automatic.editor.insertText("(", replacementRange: NSRange(location: NSNotFound, length: 0))
        automatic.editor.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        automatic.spin()
        XCTAssertEqual(automatic.store.text, "(x)")
        automatic.editor.insertText(")", replacementRange: NSRange(location: NSNotFound, length: 0))
        automatic.spin()
        XCTAssertEqual(automatic.store.text, "(x)")
        XCTAssertEqual(automatic.editor.selectedRange().location, 3)
    }

    @MainActor
    func testOrderedListRenumberingUndoesWithTheInsertedItem() throws {
        let original = "1. first\n2. second\n3. third"
        let harness = try EditingWindow(original)
        defer { harness.close() }
        harness.editor.setSelectedRange(NSRange(location: "1. first".utf16.count, length: 0))
        harness.editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        harness.spin()
        XCTAssertEqual(harness.store.text, "1. first\n2. \n3. second\n4. third")
        harness.store.undoManager.undo()
        harness.spin()
        XCTAssertEqual(harness.store.text, original)
    }

    @MainActor
    func testRejectedFormatExplainsHowToRetryWithoutChangingCodeOrUndo() throws {
        let original = "~~~\nexample\n~~~\ntext"
        let harness = try EditingWindow(original)
        defer { harness.close() }
        let editor = harness.editor
        editor.setSelectedRange((original as NSString).range(of: "example"))
        harness.store.requestFormat(.paragraph(.taskList))
        harness.spin(until: { harness.store.formatRejection != nil })
        XCTAssertEqual(harness.store.formatRejection, .formatParagraphUnavailable)
        XCTAssertEqual(harness.store.text, original)
        XCTAssertFalse(harness.store.undoManager.canUndo)
        editor.setSelectedRange((original as NSString).range(of: "text"))
        harness.store.requestFormat(.paragraph(.taskList))
        harness.spin(until: { harness.store.formatRejection == nil })
        XCTAssertEqual(harness.store.text, "~~~\nexample\n~~~\n- [ ] text")
        XCTAssertNil(harness.store.formatRejection)
    }

    @MainActor
    func testInlineCodeStrikeAndMathShortcutsKeepSelectionAndSeparateUndo() throws {
        let original = "中文🙂"
        let harness = try EditingWindow(original)
        defer { harness.close() }
        let editor = harness.editor
        for (key, code, flags, expected) in [
            ("k", UInt16(40), NSEvent.ModifierFlags([.command, .option]), "`中文🙂`"),
            ("x", 7, [.command, .shift], "~~中文🙂~~"),
            ("b", 11, [.command, .option], "$$中文🙂$$")
        ] {
            editor.setSelectedRange(NSRange(location: 0, length: original.utf16.count))
            XCTAssertTrue(editor.performKeyEquivalent(with: harness.key(key, code: code, flags: flags)))
            harness.spin()
            XCTAssertEqual(harness.store.text, expected)
            XCTAssertEqual((editor.string as NSString).substring(with: editor.selectedRange()), original)
            harness.store.undoManager.undo()
            harness.spin()
            XCTAssertEqual(harness.store.text, original)
        }
    }

    @MainActor
    func testFormattingMenuTokensAndKeyboardShortcuts() throws {
        let harness = try EditingWindow("中文🙂")
        defer { harness.close() }
        let editor = harness.editor
        editor.setSelectedRange(NSRange(location: 0, length: editor.string.utf16.count))
        harness.store.requestFormat(.bold)
        harness.spin()
        XCTAssertEqual(harness.store.text, "**中文🙂**")
        // A fresh request toggles it; unrelated SwiftUI updates do not replay it.
        harness.store.requestFormat(.bold)
        harness.spin()
        XCTAssertEqual(harness.store.text, "中文🙂")
        XCTAssertTrue(editor.performKeyEquivalent(with: harness.key("i", code: 34, flags: .command)))
        harness.spin()
        XCTAssertEqual(harness.store.text, "*中文🙂*")
        XCTAssertTrue(editor.performKeyEquivalent(with: harness.key("2", code: 19, flags: [.command, .option])))
        harness.spin()
        XCTAssertEqual(harness.store.text, "## *中文🙂*")
        XCTAssertTrue(editor.performKeyEquivalent(with: harness.key("0", code: 29, flags: .command)))
        harness.spin()
        XCTAssertEqual(harness.store.text, "*中文🙂*")
        XCTAssertFalse(editor.performKeyEquivalent(with: harness.key("1", code: 18, flags: .command)))
    }

    @MainActor
    func testFormattingFromReadModeSwitchesToEditorWithoutReplayingInFindFields() throws {
        let harness = try EditingWindow("text")
        defer { harness.close() }
        let editor = harness.editor
        editor.setSelectedRange(NSRange(location: 0, length: 4))
        harness.store.requestFormat(.bold)
        harness.spin()
        XCTAssertEqual(harness.store.text, "**text**")
        harness.store.requestMode(.read)
        harness.spin(for: 0.5)
        XCTAssertNil(editor.window)
        harness.store.requestFormat(.italic)
        XCTAssertEqual(harness.store.text, "**text**", "the first Read-mode command must not edit hidden source")
        harness.spin(until: { editor.window != nil })
        harness.spin()
        XCTAssertNotNil(editor.window)
        XCTAssertEqual(harness.store.text, "**text**", "mounting must not apply the first request")
        XCTAssertTrue(harness.store.showsFormattingTargetNotice)
        XCTAssertTrue(harness.window.makeFirstResponder(editor))
        harness.store.requestFormat(.italic)
        harness.spin()
        XCTAssertEqual(harness.store.text, "***text***")
        XCTAssertFalse(harness.store.showsFormattingTargetNotice)
        XCTAssertTrue(harness.store.editorSession.textView === editor)
        let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 100, height: 24))
        harness.window.contentView?.addSubview(field)
        harness.window.makeFirstResponder(field)
        harness.store.requestFormat(.italic)
        harness.spin()
        XCTAssertEqual(harness.store.text, "***text***")
    }

    @MainActor
    func testFormattingFromReadModeSurvivesAnEditorFocusedAfterItMounts() throws {
        let harness = try EditingWindow("text")
        defer { harness.close() }
        let editor = harness.editor
        editor.setSelectedRange(NSRange(location: 0, length: 4))
        harness.store.requestMode(.read)
        harness.spin(until: { editor.window == nil })
        // Keep the keyboard from the editor through the switch back, so it is
        // mounted, in its window, and only then focused: the order a loaded CI
        // runner produced, which dropped a format left for the editor to apply
        // once it had focus.
        let holder = KeyboardHolder(frame: NSRect(x: 10, y: 10, width: 20, height: 20))
        defer { holder.holdsKeyboard = false }
        harness.window.contentView?.addSubview(holder)
        XCTAssertTrue(harness.window.makeFirstResponder(holder))
        harness.store.requestFormat(.bold)
        harness.spin(until: { editor.window != nil })
        harness.spin()
        XCTAssertFalse(harness.window.firstResponder === editor)
        holder.holdsKeyboard = false
        XCTAssertTrue(harness.window.makeFirstResponder(editor))
        harness.spin()
        XCTAssertEqual(harness.store.text, "text", "focus arriving later must not apply the first request")
        harness.store.requestFormat(.bold)
        harness.spin()
        XCTAssertEqual(harness.store.text, "**text**")
        // Only the second command edits through the native undo path.
        harness.store.undoManager.undo()
        harness.spin()
        XCTAssertEqual(harness.store.text, "text")
    }

    @MainActor
    func testChineseMarkedTextLetsReturnAndAllEditingCommandsPassThrough() throws {
        let harness = try EditingWindow("- ")
        defer { harness.close() }
        let editor = harness.editor
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        editor.setMarkedText("wubi", selectedRange: NSRange(location: 4, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        let markedRange = editor.markedRange()
        XCTAssertTrue(editor.hasMarkedText())
        for selector in [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)),
                         #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)),
                         #selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.cancelOperation(_:))] {
            XCTAssertFalse(harness.store.editorSession.textView(editor, doCommandBy: selector), "\(selector) must reach the input method")
        }
        XCTAssertFalse(editor.performMarkdownAction(.bold))
        harness.store.requestFormat(.italic)
        XCTAssertNil(harness.store.formatCommand)
        XCTAssertEqual(editor.markedRange(), markedRange)
        XCTAssertEqual(editor.string, "- wubi")
        XCTAssertEqual(harness.store.text, "- ", "uncommitted letters must not reach autosave")
        // The NSTextInputClient commit that Chinese IMEs issue for Return.
        editor.insertText("wubi", replacementRange: NSRange(location: NSNotFound, length: 0))
        harness.spin()
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertEqual(harness.store.text, "- wubi", "committing Latin letters must not continue the list")
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        harness.spin()
        XCTAssertEqual(harness.store.text, "- wubi\n- ", "only the next Return continues the list")
    }

    @MainActor
    func testFormattingAutosavesThroughTheExistingDocumentPipeline() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("md2-editing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("test.md")
        try "text".write(to: url, atomically: true, encoding: .utf8)
        let harness = try EditingWindow("text", fileURL: url)
        defer { harness.close() }
        XCTAssertFalse(harness.store.isDirty)
        harness.editor.setSelectedRange(NSRange(location: 0, length: 4))
        harness.store.requestFormat(.bold)
        harness.spin()
        XCTAssertTrue(harness.store.isDirty)
        let deadline = Date().addingTimeInterval(7)
        while Date() < deadline, harness.store.isDirty { harness.spin(for: 0.1) }
        XCTAssertFalse(harness.store.isDirty)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "**text**")
        XCTAssertTrue(harness.store.undoManager.canUndo)
    }
}

/// Keeps first responder until told to let go.
private final class KeyboardHolder: NSView {
    var holdsKeyboard = true
    override var acceptsFirstResponder: Bool { true }
    override func resignFirstResponder() -> Bool { !holdsKeyboard }
}

@MainActor
private final class EditingWindow: NSObject, NSWindowDelegate {
    let store = DocumentStore()
    let window: NSWindow
    let suite = "MarkdownEditingGUITests-\(UUID().uuidString)"
    var editor: MarkdownSourceTextView { store.editorSession.textView as! MarkdownSourceTextView }

    init(_ text: String, fileURL: URL? = nil) throws {
        _ = NSApplication.shared
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 650),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!)
        settings.defaultMode = .write
        settings.newDocumentMode = .write
        settings.showsOutlineByDefault = false
        if let fileURL { store.open(fileURL) } else { store.text = text }
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.delegate = self
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 650))
        let hosting = NSHostingView(rootView: ContentView(document: store, settings: settings, onOpen: {}))
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        window.contentView = container
        window.makeKeyAndOrderFront(nil)
        spin(for: 0.4)
        _ = try XCTUnwrap(store.editorSession.textView)
        XCTAssertTrue(window.makeFirstResponder(editor))
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { store.undoManager }

    func close() {
        window.orderOut(nil)
        window.contentView = nil
        window.delegate = nil
        spin()
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    func spin(for duration: TimeInterval = 0.15) {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            autoreleasepool { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        }
    }

    func spin(until condition: () -> Bool, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            autoreleasepool { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        }
    }

    func key(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                         windowNumber: window.windowNumber, context: nil, characters: characters,
                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
    }
}

extension MarkdownEditingGUITests {
    @MainActor
    func testContainerConversionIsAtomicAndUndoable() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1", "Requires AppKit undo and responder chain")
        let text = "- first\n  > quoted\n  - child"
        let harness = try EditingWindow(text)
        defer { harness.close() }
        let editor = harness.editor
        let partial = NSRange(location: 2, length: 16)
        editor.setSelectedRange(partial)
        let dirty = harness.store.isDirty
        XCTAssertTrue(editor.performMarkdownAction(.paragraph(.orderedList)))
        XCTAssertEqual(Array(editor.string.utf8), Array(text.utf8))
        XCTAssertEqual(editor.selectedRange(), partial)
        XCTAssertEqual(harness.store.isDirty, dirty)
        XCTAssertEqual(harness.store.formatRejection, .formatParagraphUnavailable)
        XCTAssertFalse(harness.store.undoManager.canUndo)
        editor.setSelectedRange(NSRange(location: 0, length: text.utf16.count))
        XCTAssertTrue(editor.performMarkdownAction(.paragraph(.orderedList)))
        harness.spin()
        let result = "1. first\n   > 1. quoted\n   1. child"
        XCTAssertEqual(harness.store.text, result)
        let rendered = MarkdownRenderer().render(result).body
        XCTAssertTrue(rendered.contains("<li data-md2-source-line=\"1\" data-md2-source-end-line=\"3\">first"))
        harness.store.undoManager.undo()
        harness.spin()
        XCTAssertEqual(Array(harness.store.text.utf8), Array(text.utf8))
        XCTAssertFalse(harness.store.undoManager.canUndo)
        harness.store.undoManager.redo()
        harness.spin()
        XCTAssertEqual(harness.store.text, result)
    }

    @MainActor
    func testMathRefusalPreservesSelectionAndUndo() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1", "Requires AppKit undo and responder chain")
        let source = "- x\n  - nested\n\n正文😀"
        let harness = try EditingWindow(source)
        defer { harness.close() }
        let editor = harness.editor
        let rejected = (source as NSString).range(of: "x")
        editor.setSelectedRange(rejected)
        XCTAssertTrue(editor.performMarkdownAction(.mathBlock))
        XCTAssertEqual(editor.selectedRange(), rejected)
        XCTAssertEqual(Array(harness.store.text.utf8), Array(source.utf8))
        XCTAssertEqual(harness.store.formatRejection, .formatMathUnavailable)
        XCTAssertTrue(L10n.text(.formatMathUnavailable, language: .english).contains("top-level"))
        XCTAssertTrue(L10n.text(.formatMathUnavailable, language: .zhHans).contains("顶层"))
        XCTAssertFalse(harness.store.undoManager.canUndo)
        editor.setSelectedRange((source as NSString).range(of: "正文😀"))
        XCTAssertTrue(editor.performMarkdownAction(.mathBlock))
        harness.spin()
        XCTAssertTrue(harness.store.text.hasSuffix("$$正文😀$$"))
        harness.store.undoManager.undo()
        harness.spin()
        XCTAssertEqual(harness.store.text, source)
        XCTAssertFalse(harness.store.undoManager.canUndo)
    }
}
