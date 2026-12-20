import AppKit
import Testing
@testable import MD2App
@testable import MD2Core

struct WritingWorkflowTests {
    @Test(arguments: ["变量🙂", "a`b", "x``y", "`leading", "trailing`", "`", "  pad  ", "   ", ""])
    func inlineCodePreservesLiteralContentAndSelection(_ value: String) throws {
        let initial = "前🙂" + value + "后"
        let selection = NSRange(location: 3, length: value.utf16.count)
        let edit = try #require(MarkdownEditing.edit(initial, selection: selection, action: .inlineCode))
        let result = (initial as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
        #expect((result as NSString).substring(with: edit.selection) == value)
        if !value.isEmpty {
            #expect(MarkdownRenderer().render(result).body.contains("<code>\(value)</code>"))
        }
        let undo = try #require(MarkdownEditing.edit(result, selection: edit.selection, action: .inlineCode))
        #expect((result as NSString).replacingCharacters(in: undo.range, with: undo.replacement) == initial)
        #expect(undo.selection == selection)
    }

    @Test func emptyStrikeSelectsASpacerAndNeverTurnsFollowingTextIntoCode() throws {
        let source = "\n\n## Next"
        let edit = try #require(MarkdownEditing.edit(source, selection: NSRange(location: 0, length: 0), action: .strikethrough))
        let inserted = edit.replacement + source
        let typed = (inserted as NSString).replacingCharacters(in: edit.selection, with: "旧版")
        #expect(!MarkdownRenderer().render(inserted).body.contains("<pre"))
        #expect(MarkdownRenderer().render(typed).body.contains("<del>旧版</del>"))
        let toggle = try #require(MarkdownEditing.edit(typed, selection: NSRange(location: 2, length: 2), action: .strikethrough))
        #expect(toggle.replacement == "旧版")
        #expect(MarkdownEditing.edit("~x", selection: NSRange(location: 0, length: 2), action: .strikethrough) == nil)
        let fence = "~~~~\nx\n~~~~\n## Next"
        #expect(MarkdownEditing.edit(fence, selection: NSRange(location: 2, length: 0), action: .strikethrough) == nil)
        let multiple = "~~a~~ 与 ~~b~~"
        #expect(MarkdownEditing.edit(multiple, selection: NSRange(location: 0, length: multiple.utf16.count),
                                     action: .strikethrough) == nil)
    }

    @Test func selectedSpansAndAmbiguousDelimiters() throws {
        for (input, action, expected) in [("`` `中文` ``", MarkdownEditing.Action.inlineCode, "`中文`"),
                                          ("~~已取消~~", .strikethrough, "已取消")] {
            let edit = try #require(MarkdownEditing.edit(input, selection: NSRange(location: 0, length: input.utf16.count), action: action))
            #expect(edit.replacement == expected)
            #expect(edit.selection == NSRange(location: 0, length: expected.utf16.count))
        }
        #expect(MarkdownEditing.edit("$$x$$", selection: NSRange(location: 0, length: 5), action: .mathBlock) == nil)
    }

    @Test(arguments: ["\n", "\n\n", "\r\n", "\r", "\u{2028}"])
    func inlineCommandsRejectLineBreaks(_ ending: String) {
        let source = "中🙂" + ending + "文"
        let selection = NSRange(location: 0, length: source.utf16.count)
        for action in [MarkdownEditing.Action.bold, .italic, .strikethrough, .inlineCode] {
            #expect(MarkdownEditing.edit(source, selection: selection, action: action) == nil)
        }
    }

    @Test(arguments: [(MarkdownEditing.Action.bold, "**"), (.italic, "*")])
    func emphasisRoundTripsUTF16Selections(_ action: MarkdownEditing.Action, _ marker: String) throws {
        let prefix = "前🙂\r\n"
        let value = "中文🙂e\u{301}"
        let source = prefix + value + "后"
        let selection = NSRange(location: prefix.utf16.count, length: value.utf16.count)
        let edit = try #require(MarkdownEditing.edit(source, selection: selection, action: action))
        let result = (source as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
        #expect(result.utf16.elementsEqual((prefix + marker + value + marker + "后").utf16))
        #expect((result as NSString).substring(with: edit.selection).utf16.elementsEqual(value.utf16))
        let toggle = try #require(MarkdownEditing.edit(result, selection: edit.selection, action: action))
        let restored = (result as NSString).replacingCharacters(in: toggle.range, with: toggle.replacement)
        #expect(restored.utf16.elementsEqual(source.utf16))
        #expect(toggle.selection == selection)
    }

    @Test func mathBlockUsesDocumentLineEndingsAndSelectsOnlyTeX() throws {
        for newline in ["\n", "\r", "\r\n"] {
            for tex in ["", "x^2", "α\(newline)β", "a" + newline] {
                let source = "前🙂" + tex + "后" + newline
                let selection = NSRange(location: 3, length: tex.utf16.count)
                let edit = try #require(MarkdownEditing.edit(source, selection: selection, action: .mathBlock))
                let result = (source as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
                #expect((result as NSString).substring(with: edit.selection) == tex)
                #expect(result.hasPrefix("前🙂" + newline + "$$"))
                #expect(result.hasSuffix("$$" + newline + "后" + newline))
                if tex == "x^2" {
                    let mapped = MarkdownRenderer().render(result, includeDisplayFormulaEdits: true)
                    #expect(mapped.displayFormulaEdits[2]?.range == edit.selection)
                }
            }
        }
    }

    @Test func indexedStylingEqualsCompleteScanIncludingOverlapsAndLineEndings() {
        let source = String(repeating: "# 标题🙂\r\n> **bold\r\nsecond**\n  - [x] task\r\n```\r\n\r\n    `x`\r\n```\n[**链接**](url) and *斜体*\n", count: 17)
        let plan = MarkdownStylePlan(source)
        for offset in stride(from: 0, to: source.utf16.count, by: 3) {
            for length in [1, 35, 2000] {
                let range = NSRange(location: offset, length: length)
                let expected = plan.spans.compactMap { span -> MarkdownStylePlan.Span? in
                    let clipped = NSIntersectionRange(range, span.range)
                    return clipped.length > 0 ? .init(range: clipped, kind: span.kind) : nil
                }
                var actual: [MarkdownStylePlan.Span] = []
                plan.forEachSpan(intersecting: range) { actual.append(.init(range: $1, kind: $0.kind)) }
                #expect(expected == actual)
            }
        }
    }

    @Test @MainActor func strikeStyleIsLocalAndNeverPaintsLiteralCode() throws {
        let editor = NSTextView()
        editor.string = "~~完成🙂~~\n`~~code~~`\n~~~\n~~fenced~~\n~~~\n  + [X] item"
        MarkdownTextStyler.apply(to: editor)
        let storage = try #require(editor.textStorage)
        let source = editor.string as NSString
        func struck(_ text: String) -> Bool {
            storage.attribute(.strikethroughStyle, at: source.range(of: text).location, effectiveRange: nil) != nil
        }
        #expect(struck("完成"))
        #expect(!struck("code"))
        #expect(!struck("fenced"))
        #expect(!struck("item"))
        let marker = try #require(MarkdownStylePlan(editor.string).spans.first { $0.kind == .marker })
        #expect(source.substring(with: marker.range) == "  + [X] ")
    }

    @Test @MainActor func editorOnlySettingsLeavePreviewRenderingAlone() {
        let suite = "test.preview.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.language = .english
        let initial = settings.previewConfiguration
        settings.usesFocusMode.toggle()
        settings.usesTypewriterScrolling.toggle()
        settings.showsLineNumbersInEditor.toggle()
        settings.zoomIn()
        #expect(settings.previewConfiguration == initial)
        settings.enablesHighlight.toggle()
        #expect(settings.previewConfiguration != initial)
        settings.enablesHighlight.toggle()
        settings.language = .zhHans
        #expect(settings.previewConfiguration != initial)
    }

    @Test func existingModeAssignmentsSurviveNewShortcutConflicts() {
        let custom = ModeShortcutConfiguration(edit: .init(key: "k", modifiers: [.command, .option]),
                                               preview: .command("8"), sideBySide: ModeShortcutConfiguration.default.edit)
        let restored = ModeShortcutValidator.restoring(custom)
        #expect(ModeShortcutValidator.isValidConfiguration(restored))
        #expect(restored.sideBySide == custom.sideBySide)
        #expect(restored.preview == custom.preview)
        #expect(restored.edit == ModeShortcutConfiguration.default.preview)
    }

    @Test @MainActor func closedHistoryIsSessionOnlyBoundedAndClearedWithRecents() {
        let suite = "test.reopen.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let recorder = SystemRecentDocumentsRecorder(defaults: defaults)
        let model = RecentDocumentsModel(recorder: recorder)
        let urls = (0...21).map { URL(fileURLWithPath: "/tmp/file\($0).md") }
        for url in urls { model.didClose(url) }
        model.didClose(urls[15])
        #expect(model.closedURLs.count == 20)
        #expect(RecentDocumentsModel(recorder: recorder).closedURLs.isEmpty)
        #expect(model.popClosed() == urls[15])
        model.note(urls[21])
        #expect(model.popClosed() == urls[20])
        model.clear()
        #expect(model.popClosed() == nil)
        let reopen = ModeKeyboardShortcut(key: "t", modifiers: [.command, .shift])
        #expect(ModeShortcutValidator.validate(reopen, for: .write, in: .default) == .appCommand(.reopenClosed))
    }
}
