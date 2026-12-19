import AppKit
import SwiftUI
import XCTest
@testable import MD2App

final class FocusModeGUITests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
                          "Set MD2_RUN_GUI_TESTS=1 to run native focus mode tests.")
    }

    @MainActor
    func testOnlyInactiveLinesDimInBothAppearancesAndTogglingRestoresTheSource() throws {
        let text = "Before\r\n" + String(repeating: "Writing 中文 ", count: 22) + "End\r\nAfter"
        let source = text as NSString
        let first = source.range(of: "Before")
        let active = source.range(of: "Writing")
        let wrapped = source.range(of: "End")
        let last = source.range(of: "After")
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let harness = InteractionTestWindow()
            defer { harness.close() }
            harness.window.appearance = NSAppearance(named: appearance)
            harness.settings.showsLineNumbersInEditor = true
            harness.store.text = text
            harness.host(ContentView(document: harness.store, settings: harness.settings, onOpen: {}))
            let editor = try XCTUnwrap(harness.store.editorSession.textView as? MarkdownSourceTextView)
            let caret = NSRange(location: active.location, length: 0)
            editor.setSelectedRange(caret)
            harness.spin()

            let probes = [first, active, wrapped, last].map { harness.targetRect($0, in: editor) }
            XCTAssertGreaterThan(probes[2].minY, probes[1].maxY, "the active source line must soft wrap")
            func samples() throws -> [CGFloat] {
                try probes.map { try ink(in: $0, editor: editor) }
            }
            let normal = try samples()
            let original = NSAttributedString(attributedString: try XCTUnwrap(editor.textStorage))
            XCTAssertTrue(normal.allSatisfy { $0 > 0.5 })
            harness.settings.usesFocusMode = true
            harness.spin(until: { editor.usesFocusMode })
            let focused = try samples()
            for index in [0, 3] {
                XCTAssertEqual(focused[index], 0.62 * normal[index], accuracy: 0.08, appearance.rawValue)
            }
            for index in [1, 2] {
                XCTAssertEqual(focused[index], normal[index], accuracy: 0.02, appearance.rawValue)
            }
            XCTAssertEqual(editor.selectedRange(), caret)
            editor.setSelectedRange(NSRange(location: last.location, length: 0))
            let moved = try samples()
            XCTAssertEqual(moved[1], 0.62 * normal[1], accuracy: 0.08)
            XCTAssertEqual(moved[3], normal[3], accuracy: 0.02)
            harness.settings.usesFocusMode = false
            harness.spin(until: { !editor.usesFocusMode })
            XCTAssertEqual(try samples(), normal)
            XCTAssertEqual(editor.textStorage, original)
            XCTAssertEqual(Data(harness.store.text.utf8), Data(text.utf8))
            XCTAssertFalse(harness.store.undoManager.canUndo)
        }
    }

    @MainActor
    func testHiddenFindKeepsOnlyMatchedTextOpaqueOnInactiveLines() throws {
        let harness = InteractionTestWindow()
        defer { harness.close() }
        harness.window.appearance = NSAppearance(named: .darkAqua)
        harness.settings.usesFocusMode = true
        let source = "Letter nearby\n\nLetter here"
        harness.store.text = source
        harness.host(ContentView(document: harness.store, settings: harness.settings, onOpen: {}))
        let editor = try XCTUnwrap(harness.store.editorSession.textView as? MarkdownSourceTextView)
        let first = (source as NSString).range(of: "Letter")
        let last = (source as NSString).range(of: "Letter", options: .backwards)
        let neighbor = (source as NSString).range(of: "nearby")

        harness.store.requestFind(.show)
        harness.spin(until: { harness.queryField != nil })
        try harness.enterQuery("Letter")
        harness.spin(until: { editor.selectedRange().location == first.upperBound })
        try harness.press(.closeFind)
        XCTAssertTrue(editor.performKeyEquivalent(with: harness.findKey()))
        harness.spin(until: { editor.usesFocusMode && editor.selectedRange().location == last.upperBound })
        XCTAssertEqual(editor.selectedRange().location, last.upperBound)
        XCTAssertNil(harness.queryField)
        let layout = try XCTUnwrap(editor.layoutManager as? CodeBlockLayoutManager)
        XCTAssertEqual(layout.focusedCharacters?.location, last.location)
        XCTAssertEqual(layout.temporaryAttribute(.foregroundColor, atCharacterIndex: first.location,
                                                  effectiveRange: nil) as? NSColor, EditorFindHighlightStyle.normalForeground)

        let hitRect = harness.targetRect(first, in: editor)
        let neighborRect = harness.targetRect(neighbor, in: editor)
        let hit = try ink(in: hitRect, editor: editor)
        let dimmed = try ink(in: neighborRect, editor: editor)
        harness.settings.usesFocusMode = false
        harness.spin(until: { !editor.usesFocusMode })
        XCTAssertGreaterThan(hit, 0.4)
        XCTAssertEqual(hit, try ink(in: hitRect, editor: editor), accuracy: 0.02)
        XCTAssertEqual(dimmed, 0.62 * (try ink(in: neighborRect, editor: editor)), accuracy: 0.08)
    }

    @MainActor
    func testSelectionFindAndMarkedTextInSplitWithTypewriterScrolling() throws {
        let harness = InteractionTestWindow()
        defer { harness.close() }
        let original = "one\r\n二🙂\r\nthree\r\n"
        let source = original as NSString
        let second = source.range(of: "二🙂\r\n")
        let third = source.range(of: "three")
        harness.store.text = original
        harness.settings.usesFocusMode = true
        harness.settings.usesTypewriterScrolling = true
        harness.host(ContentView(document: harness.store, settings: harness.settings, onOpen: {}))
        let editor = try XCTUnwrap(harness.store.editorSession.textView as? MarkdownSourceTextView)
        let layout = try XCTUnwrap(editor.layoutManager as? CodeBlockLayoutManager)
        harness.store.requestMode(.split)
        harness.spin(until: { !harness.descendants(NSSplitView.self).isEmpty })
        XCTAssertFalse(harness.descendants(NSSplitView.self).isEmpty)
        XCTAssertTrue(harness.window.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(1..<third.location))
        XCTAssertEqual(layout.focusedCharacters, NSRange(0..<third.location))
        editor.setSelectedRange(NSRange(location: source.length, length: 0))
        XCTAssertEqual(layout.focusedCharacters, NSRange(location: source.length, length: 0))
        harness.store.requestFind(.show)
        harness.spin(until: { harness.queryField != nil && !editor.usesFocusMode })
        XCTAssertNil(layout.focusedCharacters)
        try harness.enterQuery("二")
        harness.spin(until: { editor.selectedRange().location == second.location + 1 })
        XCTAssertNotNil(layout.temporaryAttribute(.backgroundColor, atCharacterIndex: second.location, effectiveRange: nil))
        try harness.press(.closeFind)
        harness.spin(until: { layout.focusedCharacters == second })
        XCTAssertEqual(layout.focusedCharacters, second)
        XCTAssertTrue(harness.window.makeFirstResponder(editor))
        let insertion = NSRange(location: NSNotFound, length: 0)
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: insertion)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(harness.store.text, original)
        editor.insertText("你", replacementRange: insertion)
        XCTAssertTrue(harness.store.text.contains("二你🙂"))
        harness.store.undoManager.undo()
        XCTAssertEqual(harness.store.text, original)
        XCTAssertEqual(layout.focusedCharacters, second)
    }

    /// Peak text-to-paper difference at an actual TextKit glyph, independent
    /// of foreground polarity, display scale and subpixel antialiasing.
    @MainActor
    private func ink(in rect: NSRect, editor: NSTextView) throws -> CGFloat {
        let probe = rect.integral
        let bitmap = try XCTUnwrap(editor.bitmapImageRepForCachingDisplay(in: probe))
        editor.cacheDisplay(in: probe, to: bitmap)
        var low: CGFloat = 1, high: CGFloat = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                low = min(low, color.redComponent)
                high = max(high, color.redComponent)
            }
        }
        return high - low
    }
}
