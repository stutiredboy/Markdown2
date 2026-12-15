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
        for action in [MarkdownEditing.Action.strikethrough, .inlineCode] {
            #expect(MarkdownEditing.edit("a\nb", selection: NSRange(location: 0, length: 3), action: action) == nil)
        }
        #expect(MarkdownEditing.edit("$$x$$", selection: NSRange(location: 0, length: 5), action: .mathBlock) == nil)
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

    @Test func mathBlockWithoutLineEndingKeepsSelectedBytesAndInsertionPoints() throws {
        let result = try checkMathEdit("前🙂x后", at: NSRange(location: 3, length: 1),
                                       expected: "前🙂\n$$x$$\n后", selection: NSRange(location: 6, length: 1))
        let mapped = MarkdownRenderer().render(result, includeDisplayFormulaEdits: true).displayFormulaEdits[2]
        #expect(mapped?.range == NSRange(location: 6, length: 1))
        for (offset, expected, caret) in [(0, "$$$$\nab", 2), (1, "a\n$$$$\nb", 4), (2, "ab\n$$$$", 5)] {
            try checkMathEdit("ab", at: NSRange(location: offset, length: 0),
                              expected: expected, selection: NSRange(location: caret, length: 0))
        }
        let empty = NSRange(location: 0, length: 0)
        let inside = NSRange(location: 2, length: 0)
        try checkMathEdit("", at: empty, expected: "$$$$", selection: inside)
        try checkMathEdit("$$$$", at: inside, expected: "", selection: empty)
        try checkMathEdit(" ", at: NSRange(location: 1, length: 0),
                          expected: " \n$$$$", selection: NSRange(location: 4, length: 0))
        try checkMathEdit(" x ", at: NSRange(location: 0, length: 3),
                          expected: "$$ x $$", selection: NSRange(location: 2, length: 3))
        try checkMathEdit("$$x$$", at: NSRange(location: 2, length: 1),
                          expected: "x", selection: NSRange(location: 0, length: 1))
    }

    @Test func mathBlockKeepsSelectedLineEndingsAndUsesLocalSeparators() throws {
        try checkMathEdit("a\nb", at: NSRange(location: 1, length: 1),
                          expected: "a\n$$\n\n$$\nb", selection: NSRange(location: 5, length: 1))
        for ending in ["\n", "\r", "\r\n"] {
            let width = ending.utf16.count
            let multiline = "α\(ending)β"
            let terminated = "a\(ending)"
            try checkMathEdit(multiline, at: NSRange(location: 0, length: width + 2),
                              expected: "$$\(ending)\(multiline)\(ending)$$",
                              selection: NSRange(location: width + 2, length: width + 2))
            try checkMathEdit(terminated, at: NSRange(location: 0, length: width + 1),
                              expected: "$$\(ending)\(terminated)$$\(ending)",
                              selection: NSRange(location: width + 2, length: width + 1))
            try checkMathEdit(terminated, at: NSRange(location: width + 1, length: 0),
                              expected: "\(terminated)$$$$", selection: NSRange(location: width + 3, length: 0))
        }
        try checkMathEdit("head\r\nab", at: NSRange(location: 7, length: 0),
                          expected: "head\r\na\r\n$$$$\r\nb", selection: NSRange(location: 11, length: 0))
        try checkMathEdit("head\nab\r\nlast", at: NSRange(location: 6, length: 0),
                          expected: "head\na\r\n$$$$\r\nb\r\nlast", selection: NSRange(location: 10, length: 0))
        let original = "前\r\n😀x"
        let before = NSRange(location: 3, length: 3)
        let after = NSRange(location: 5, length: 3)
        try checkMathEdit(original, at: before, expected: "前\r\n$$😀x$$", selection: after)
        try checkMathEdit("前\r\n$$😀x$$", at: after, expected: original, selection: before)
    }

    @Test func mathBlockRejectsWhitespaceAndPartialCharacters() {
        for (source, location, length) in [(" ", 0, 1), ("a\r\nb", 2, 0), ("😀", 1, 0), ("e\u{301}", 1, 1)] {
            let selection = NSRange(location: location, length: length)
            #expect(MarkdownEditing.edit(source, selection: selection, action: .mathBlock) == nil)
        }
    }

    @discardableResult
    private func checkMathEdit(_ source: String, at selection: NSRange, expected: String,
                               selection expectedSelection: NSRange) throws -> String {
        let edit = try #require(MarkdownEditing.edit(source, selection: selection, action: .mathBlock))
        let original = source as NSString
        let result = original.replacingCharacters(in: edit.range, with: edit.replacement)
        #expect(result.utf8.elementsEqual(expected.utf8))
        #expect(edit.selection == expectedSelection)
        let selected = try #require(Range(edit.selection, in: result))
        #expect(selected.lowerBound == result.endIndex || result.indices.contains(selected.lowerBound))
        #expect(selected.upperBound == result.endIndex || result.indices.contains(selected.upperBound))
        #expect(result[selected].utf8.elementsEqual(original.substring(with: selection).utf8))
        let resultSource = result as NSString
        let inserted = NSRange(location: edit.range.location, length: edit.replacement.utf16.count)
        let undone = resultSource.replacingCharacters(in: inserted, with: original.substring(with: edit.range))
        #expect(undone.utf8.elementsEqual(source.utf8))
        return result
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
        #expect(ModeShortcutValidator.validate(reopen, for: .write, in: .default) == .appCommand(commandName: "Reopen Closed File"))
    }
}

extension WritingWorkflowTests {
    @Test func strikeRespectsResolvedTokenScopes() throws {
        for (source, selected) in [
            ("https://example.com/abc", "bc"),
            ("<https://example.com/abc>", "bc"),
            ("[label][]\n\n[label]: /doc", "lab"),
            ("<b>xx</b>", "<b>xx"),
            ("![alt](i.png){#fig:one}", "![alt](i.png){#fig:one}"),
            ("[label](url)", "bel]("),
            ("# Title", "# Title")
        ] {
            let range = (source as NSString).range(of: selected)
            #expect(MarkdownEditing.edit(source, selection: range, action: .strikethrough) == nil,
                    Comment(rawValue: source))
        }
        for (source, selected, rendered) in [
            ("[label](url)", "bel", "<a href=\"url\">la<del>bel</del></a>"),
            ("~~[label](url)~~", "bel", "<del><a href=\"url\">la<del>bel</del></a></del>"),
            ("[label][key]\n\n[key]: /doc", "lab", "<a href=\"/doc\"><del>lab</del>el</a>"),
            ("<b>xx</b>", "<b>xx</b>", "<del><b>xx</b></del>"),
            ("![alt](i.png){#fig:one}", "alt", "Figure 1: <del>alt</del>"),
            ("![alt](i.png)", "![alt](i.png)", "<del><img src=\"i.png\" alt=\"alt\"></del>")
        ] {
            let range = (source as NSString).range(of: selected)
            let adding = try #require(MarkdownEditing.edit(source, selection: range, action: .strikethrough),
                                      Comment(rawValue: source))
            let changed = (source as NSString).replacingCharacters(in: adding.range, with: adding.replacement)
            #expect((changed as NSString).substring(with: adding.selection) == selected)
            #expect(MarkdownRenderer().render(changed).body.contains(rendered), Comment(rawValue: changed))
            let removing = try #require(MarkdownEditing.edit(changed, selection: adding.selection, action: .strikethrough))
            #expect((changed as NSString).replacingCharacters(in: removing.range, with: removing.replacement).utf8.elementsEqual(source.utf8))
            #expect(removing.selection == range)
            if source.hasPrefix("~~[") {
                #expect(MarkdownRenderer.inlineSyntaxRanges(changed).strike == [
                    NSRange(location: 0, length: 20), NSRange(location: 5, length: 7)
                ])
            }
        }
    }

    @Test func codeRangeFastPathDifferential() {
        let marks = ["`code`", "``a`b``", "`unfinished", "\\`escaped`", "~~literal~~"]
        for newline in ["\n", "\r", "\r\n"] {
            for prefix in ["中文 " , "👩‍💻 ", "# ", "- ", "> ", "    ", "1. ", "<code>", "["] {
                for mark in marks {
                    for tail in ["next", "> next", "`next`", "| next", "下一段 ~"] {
                        let input = prefix + mark + newline + tail
                        let fast = MarkdownRenderer.inlineSyntaxRanges(input)
                        let traced = MarkdownRenderer.inlineSyntaxRanges(input, checkingContext: true)
                        #expect(fast.inlineCode == traced.inlineCode && fast.strike == traced.strike, Comment(rawValue: input))
                    }
                }
            }
        }
        let sample = "👩‍💻\r\n中e\u{301} `x`"
        #expect(MarkdownRenderer.inlineSyntaxRanges(sample).inlineCode == [NSRange(location: 11, length: 3)])
        let across = "`a\r\nb`"
        #expect(MarkdownRenderer.inlineSyntaxRanges(across).inlineCode == [NSRange(location: 0, length: 6)])
    }

    @Test func commonCodeSpansAgreeWithFullStructureWalk() {
        for source in [
            "# Heading with `code`\r\n\r\n中文😀 **bold** and ``a`b``.\r\n\r\n- a `token`\r\n",
            "normal `multi\nline` text",
            "> quote with `code`\n> ~~~\n> `literal`\n> ~~~",
            "~~~\n`literal`\n~~~",
            "```\n`literal`\n```",
            "--- \nkey: `opaque`\n---\n\ntext `code`",
            "[$x$ and `code`](https://example.com)",
            "left ``outer `inner` end`` right\rlist item `x`"
        ] {
            let common = MarkdownRenderer.inlineSyntaxRanges(source)
            let complete = MarkdownRenderer.inlineSyntaxRanges(source, checkingContext: true)
            #expect(common.inlineCode == complete.inlineCode, Comment(rawValue: source))
        }
    }

    @Test func mathBlockRequiresStandaloneSource() throws {
        for (source, token) in [
            ("- x\n  - nested", "x"),
            ("> quoted\n> x\n> text", "x"),
            ("~~~\nliteral\n~~~\n# after", "literal"),
            ("~~~\nliteral", "literal"),
            ("    literal", "literal"),
            ("text \u{60}literal\u{60}", "literal"),
            ("| h | j |\n| --- | --- |\n| x | y |", "x"),
            ("---\ntitle: literal\n---", "literal"),
            ("前\r\n😀x", "\r")
        ] {
            let selected = (source as NSString).range(of: token, options: .literal)
            #expect(MarkdownEditing.edit(source, selection: selected, action: .mathBlock) == nil)
        }
        let source = "前\r\n😀x"
        let edit = try #require(MarkdownEditing.edit(source, selection: NSRange(location: 3, length: 3), action: .mathBlock))
        let output = (source as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
        #expect(output.utf8.elementsEqual("前\r\n$$😀x$$".utf8))
        #expect(edit.selection == NSRange(location: 5, length: 3))
        let mapped = MarkdownRenderer().render(output, includeDisplayFormulaEdits: true).displayFormulaEdits[2]
        #expect(mapped?.range == edit.selection)
        let reverse = try #require(MarkdownEditing.edit(output, selection: edit.selection, action: .mathBlock))
        #expect((output as NSString).replacingCharacters(in: reverse.range, with: reverse.replacement) == source)
    }

    @Test func strikeRequiresUnescapedMatchedDelimiters() throws {
        for slashes in 1...3 {
            let source = "old" + String(repeating: "\\", count: slashes)
            let range = NSRange(location: 0, length: source.utf16.count)
            let edit = MarkdownEditing.edit(source, selection: range, action: .strikethrough)
            if slashes.isMultiple(of: 2) {
                let added = try #require(edit)
                #expect(MarkdownRenderer().render(added.replacement).body.contains("<del>"))
                for selection in [added.selection, NSRange(location: 0, length: added.replacement.utf16.count)] {
                    let removed = try #require(MarkdownEditing.edit(added.replacement, selection: selection, action: .strikethrough))
                    #expect(removed.replacement == source)
                }
            } else {
                #expect(edit == nil)
            }
        }
        for text in ["x~y", "[label](https://example.com)", "<em>text</em>", "\u{60}\u{60}literal ~~\u{60}\u{60}"] {
            let edit = try #require(MarkdownEditing.edit(text, selection: NSRange(location: 0, length: text.utf16.count),
                                                        action: .strikethrough))
            #expect(MarkdownRenderer().render(edit.replacement).body.contains("<del>"))
        }
        let code = "\u{60}\u{60}a\u{60}b ~~lit~~\u{60}\u{60}"
        #expect(MarkdownEditing.edit(code, selection: (code as NSString).range(of: "lit"), action: .strikethrough) == nil)
    }
}
