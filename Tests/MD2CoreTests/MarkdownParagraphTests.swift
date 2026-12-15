import AppKit
import Testing
@testable import MD2App
@testable import MD2Core

struct MarkdownParagraphTests {
    typealias Style = MarkdownEditing.ParagraphStyle

    private func apply(_ style: Style, to text: String, selection: NSRange? = nil) throws -> (String, NSRange) {
        let selected = selection ?? NSRange(location: 0, length: text.utf16.count)
        let edit = try #require(MarkdownEditing.edit(text, selection: selected, action: .paragraph(style)))
        let result = (text as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
        #expect(Range(edit.selection, in: result) != nil)
        return (result, edit.selection)
    }

    @Test(arguments: [
        (Style.quote, "> "),
        (.orderedList, "1. "),
        (.unorderedList, "- "),
        (.taskList, "- [ ] ")
    ])
    func startsItemsOnEmptyLine(_ style: Style, _ prefix: String) throws {
        let (result, selection) = try apply(style, to: "")
        #expect(result == prefix)
        #expect(selection == NSRange(location: prefix.utf16.count, length: 0))
    }

    @Test func convertedLinesPreserveUTF16BoundariesAndLineEndings() throws {
        let prefix = "前言\r\n"
        let selected = "  中文🙂\r\n\r\n  e\u{301}\r"
        let text = prefix + selected + "untouched"
        let selection = (text as NSString).range(of: selected)
        let (result, updated) = try apply(.orderedList, to: text, selection: selection)
        let converted = "  1. 中文🙂\r\n\r\n  2. e\u{301}\r"
        #expect(result.utf16.elementsEqual((prefix + converted + "untouched").utf16))
        #expect((result as NSString).substring(with: updated) == converted)
        let (restored, restoredSelection) = try apply(.orderedList, to: result, selection: updated)
        #expect(restored.utf16.elementsEqual(text.utf16))
        #expect(restoredSelection == selection)
    }

    @Test func quoteWrapsExistingListsAndTogglesOneLevelAtATime() throws {
        let (quoted, selection) = try apply(.quote, to: "- [X] done\n> quoted\n  body")
        #expect(quoted == "> - [X] done\n> quoted\n>   body")
        let (restored, _) = try apply(.quote, to: quoted, selection: selection)
        #expect(restored == "- [X] done\nquoted\n  body")
        #expect(try apply(.quote, to: "  >> a\n> b").0 == "  > a\nb")
        #expect(try apply(.quote, to: "- parent\n  - child").0 == "> - parent\n>   - child")
        #expect(try apply(.unorderedList, to: "> a\n> > b").0 == "> - a\n> > - b")
    }

    @Test func taskConversionKeepsExistingStatusAndRendersLiveCheckboxes() throws {
        let input = "> + [X] 已办\n> 99) [x] 完成\n> [ ] todo\n> * item\n> raw"
        let (tasks, selection) = try apply(.taskList, to: input)
        #expect(tasks == "> + [X] 已办\n> - [x] 完成\n> - [ ] todo\n> * [ ] item\n> - [ ] raw")
        let html = MarkdownRenderer().render(tasks).body
        #expect(html.components(separatedBy: "data-md2-task-line=").count - 1 == 5)
        #expect(html.components(separatedBy: " checked").count - 1 == 2)
        let (bullets, _) = try apply(.taskList, to: tasks, selection: selection)
        #expect(bullets == "> + 已办\n> - 完成\n> - todo\n> * item\n> - raw")
    }

    @Test func markerConversionsPreserveTaskTextAndChildNesting() throws {
        let text = "- [X] top\n  - child\n  - child2\n- [ ] next"
        let (result, selection) = try apply(.orderedList, to: text)
        #expect(result == "1. [X] top\n   1. child\n   2. child2\n2. [ ] next")
        #expect(MarkdownRenderer().render(result).body.components(separatedBy: "<ol").count - 1 == 2)
        let (bullets, _) = try apply(.unorderedList, to: result, selection: selection)
        #expect(bullets == text)
        #expect(try apply(.unorderedList, to: "- [x] done").0 == "[x] done")
        #expect(try apply(.orderedList, to: "9) first\nsecond").0 == "9. first\n10. second")
        #expect(try apply(.orderedList, to: "999999999. first\nsecond").0 == "999999999. first\n999999999. second")
    }

    @Test func aNarrowerParentMarkerKeepsLooseChildrenOutOfCodeBlocks() throws {
        let original = "1000. parent\n\n      - child"
        for (style, expected) in [
            (Style.unorderedList, "- parent\n\n  - child"),
            (.taskList, "- [ ] parent\n\n  - [ ] child")
        ] {
            let (converted, _) = try apply(style, to: original)
            #expect(converted == expected)
            let html = MarkdownRenderer().render(converted).body
            #expect(!html.contains("<pre"))
            #expect(html.components(separatedBy: "<ul").count - 1 == 2)
        }
    }

    @Test func changingOnlyTheParentMustNotDetachUnselectedChildren() throws {
        for (source, style, target) in [
            ("- parent\n  - child", Style.orderedList, "- parent"),
            ("1000. parent\n\n      - child", .unorderedList, "parent"),
            ("> - parent\n>   - child", .orderedList, "parent"),
            ("- parent\n  - one\n  - two", .orderedList, "parent\n  - one"),
            ("- parent\n  continuation", .orderedList, "parent"),
            ("- parent\n  - child", .unorderedList, "parent")
        ] {
            let selection = (source as NSString).range(of: target)
            #expect(MarkdownEditing.edit(source, selection: selection, action: .paragraph(style)) == nil)
        }
        let parent = NSRange(location: 0, length: 8)
        #expect(try apply(.taskList, to: "- parent\n  - child", selection: parent).0 == "- [ ] parent\n  - child")
        #expect(try apply(.orderedList, to: "- parent\n- sibling", selection: parent).0 == "1. parent\n- sibling")
    }

    @Test func partialSelectionRetainsBodyAndCaret() throws {
        let text = "before\r\n> 12) 🦊文字"
        let caret = NSRange(location: (text as NSString).range(of: "文字").location, length: 0)
        let (changed, selection) = try apply(.taskList, to: text, selection: caret)
        #expect(changed == "before\r\n> - [ ] 🦊文字")
        #expect(selection == NSRange(location: (changed as NSString).range(of: "文字").location, length: 0))
        let selected = (text as NSString).range(of: "🦊文")
        let (result, updated) = try apply(.unorderedList, to: text, selection: selected)
        #expect((result as NSString).substring(with: updated) == "🦊文")
    }

    @Test(arguments: [
        ("~~~~\n~~~\n- literal\n~~~~", "literal"),
        ("~~~\n- literal\n~~~", "~~~\n- literal"),
        ("before\n> ~~~\n> - literal\n> ~~~", "before\n> ~~~"),
        ("> ~~~\n> - literal\n> ~~~", "literal"),
        ("    - literal", "literal"),
        ("-     literal", "literal"),
        ("before\n\n    literal", "before\n\n    literal"),
        ("- parent\n\n      - literal", "literal"),
        ("- ~~~\n  - literal\n  ~~~", "literal"),
        ("~~~swift\nliteral\n~~~", "literal\n~~~")
    ])
    func rejectsCodeAtomically(_ source: String, _ fragment: String) {
        let selection = (source as NSString).range(of: fragment)
        #expect(selection.location != NSNotFound)
        for style in [Style.quote, .orderedList, .unorderedList, .taskList] {
            #expect(MarkdownEditing.edit(source, selection: selection, action: .paragraph(style)) == nil)
        }
    }

    @Test @MainActor
    func menuActionsUseNativeUndoAndRedo() throws {
        let text = "🙂 one\r\n中文 two"
        for key in ["r", "o", "u", "x"] {
            let shortcut = ModeKeyboardShortcut(key: key, modifiers: [.option, .command])
            let item = try #require(MarkdownFormatCommand.paragraphItems.first { $0.shortcut == shortcut })
            let session = MarkdownEditorSession()
            session.undoManager.groupsByEvent = false
            let editor = try #require(session.loadTextView(text: text) as? MarkdownSourceTextView)
            editor.setSelectedRange(NSRange(location: 0, length: text.utf16.count))
            session.undoManager.beginUndoGrouping()
            #expect(editor.performMarkdownAction(item.action))
            session.undoManager.endUndoGrouping()
            let changed = editor.string
            #expect(changed != text)
            #expect(session.undoManager.canUndo)
            session.undoManager.undo()
            #expect(editor.string.utf16.elementsEqual(text.utf16))
            #expect(!session.undoManager.canUndo)
            session.undoManager.redo()
            #expect(editor.string.utf16.elementsEqual(changed.utf16))
        }
    }
}

extension MarkdownParagraphTests {
    @Test func interleavedContainersPreserveAncestorsOrRefuse() throws {
        let original = "- first\n  > quoted\n  - child"
        #expect(MarkdownEditing.edit(original, selection: NSRange(location: 2, length: 16),
                                    action: .paragraph(.orderedList)) == nil)
        for (style, expected) in [
            (Style.orderedList, "1. first\n   > 1. quoted\n   1. child"),
            (.quote, "> - first\n>   > quoted\n>   - child")
        ] {
            let (converted, _) = try apply(style, to: original)
            #expect(converted.utf8.elementsEqual(expected.utf8))
            let html = MarkdownRenderer().render(converted).body as NSString
            let first = html.range(of: "<li data-md2-source-line=\"1\" data-md2-source-end-line=\"3\">first")
            let quote = html.range(of: "<blockquote data-md2-source-line=\"2\"")
            let child = html.range(of: "<li data-md2-source-line=\"3\">child</li>")
            #expect(first.location != NSNotFound && quote.location != NSNotFound && child.location != NSNotFound)
            #expect(first.location < quote.location && quote.location < child.location)
        }
        let quoted = "> - first\n>   > quoted\n>   - child"
        #expect(try apply(.orderedList, to: quoted).0 == "> 1. first\n>    > 1. quoted\n>    1. child")
    }
}
