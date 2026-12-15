import AppKit
import MD2Core
import Testing
@testable import MD2App

@MainActor
struct MarkdownStylingRangeTests {
    private func compareFull(_ editor: NSTextView) throws {
        let referenceSession = MarkdownEditorSession()
        let independent = referenceSession.loadTextView(text: editor.string)
        MarkdownTextStyler.apply(to: independent)
        let actual = try #require(editor.textStorage)
        let expected = try #require(independent.textStorage)
        actual.ensureAttributesAreFixed(in: NSRange(location: 0, length: actual.length))
        expected.ensureAttributesAreFixed(in: NSRange(location: 0, length: expected.length))
        var position = 0
        while position < actual.length {
            var actualRange = NSRange(), expectedRange = NSRange()
            let first = actual.attributes(at: position, effectiveRange: &actualRange)
            let second = expected.attributes(at: position, effectiveRange: &expectedRange)
            #expect(NSDictionary(dictionary: first) == NSDictionary(dictionary: second), "UTF-16 offset \(position)")
            position = min(NSMaxRange(actualRange), NSMaxRange(expectedRange))
        }
    }

    @Test(arguments: [false, true])
    func duplicateHeadingAndIdenticalReplacementMatchFullApply(tracked: Bool) async throws {
        for (source, replacement, range, headings) in [
            ("normal\n# Title🙂\nlast", "# Title🙂\n", NSRange(location: 7, length: 0), [7, 17]),
            ("one\n# Head\nlast", "# Head\n", NSRange(location: 4, length: 7), [4])
        ] {
            let session = MarkdownEditorSession()
            let editor = session.loadTextView(text: source)
            let revision: (@MainActor () -> UInt64?)?
            if tracked { revision = { session.structuredSourceRevision } }
            else { revision = nil }
            session.styling.schedule(in: editor, sourceRevision: revision)
            await session.styling.flush()
            editor.insertText(replacement, replacementRange: range)
            session.styling.schedule(in: editor, sourceRevision: revision)
            await session.styling.flush()
            let storage = try #require(editor.textStorage)
            for heading in headings {
                #expect((storage.attribute(.font, at: heading, effectiveRange: nil) as? NSFont)?.pointSize == 27)
            }
            try compareFull(editor)
        }
    }

    @Test func coalescedEditsRebaseAndInterruptedChunksRecover() async throws {
        let session = MarkdownEditorSession()
        let source = "# First\r\n" + String(repeating: "e\u{301}", count: 4_100) + "\n# Last\r\n"
        let editor = session.loadTextView(text: source)
        let revision: @MainActor () -> UInt64? = { session.structuredSourceRevision }
        let storage = try #require(editor.textStorage)
        session.styling.schedule(in: editor, sourceRevision: revision)
        await session.styling.flush()
        editor.insertText("# Last\r\n", replacementRange: NSRange(location: storage.length, length: 0))
        editor.insertText("~~~\n", replacementRange: NSRange(location: 0, length: 0))
        editor.insertText("", replacementRange: NSRange(location: 8, length: 2))
        var interrupted = false
        session.styling.schedule(in: editor, sourceRevision: revision, didApply: {
            guard !interrupted else { return }
            interrupted = true
            storage.replaceCharacters(in: NSRange(location: 0, length: 4), with: "")
            session.styling.schedule(in: editor, sourceRevision: revision)
        })
        await session.styling.flush()
        #expect(interrupted)
        try compareFull(editor)
    }

    @Test func strikeAndLiteralRangesAgreeWithHTML() throws {
        for (source, expectedDel, expectedCode) in [
            ("> ~~~\n> ~~lit~~\n> ~~~", false, true),
            ("\u{60}\u{60}a\u{60}b ~~lit~~\u{60}\u{60}", false, true),
            ("- item\n  ~~~\n  ~~lit~~\n  ~~~", false, true),
            ("\u{60}a\n~~lit~~\u{60}", false, true),
            ("$x_{~~lit~~}$", false, false),
            ("~~x~y~~", true, false),
            ("~~\u{60}code ~~ inside\u{60}~~", true, true),
            ("~~[label](https://example.com)~~", true, false)
        ] {
            let editor = NSTextView()
            editor.string = source
            MarkdownTextStyler.apply(to: editor)
            let storage = try #require(editor.textStorage)
            let plan = MarkdownStylePlan(source)
            let body = MarkdownRenderer().render(source).body
            #expect(body.contains("<del>") == expectedDel)
            #expect(body.contains("<code") == expectedCode)
            #expect(plan.spans.contains(where: { $0.kind == .strike }) == expectedDel)
            var styled = false
            storage.enumerateAttribute(.strikethroughStyle, in: NSRange(location: 0, length: storage.length)) { attribute, _, _ in
                styled = styled || attribute != nil
            }
            #expect(styled == expectedDel)
        }
    }

    @Test func inlineScopesMatchRenderedRangesAfterEdits() async throws {
        let marker = try NSRegularExpression(pattern: #"^\s*(?:[-*+][ \t]+(?:\[[ xX]\](?:[ \t]+|$))?|[0-9]{1,9}[.)][ \t]+)"#)
        let markers = ["- item", "  + [x] task", "\t* [ ]", "- [X]not a task", "1) one",
                       "999999999. one", "9999999999. literal", "99)missing", "\u{00a0}- Unicode indentation"]
        for line in markers {
            let source = "plain\r\n" + line
            let offset = 7
            let expected = marker.firstMatch(in: line, range: NSRange(location: 0, length: line.utf16.count))
            let actual = MarkdownStylePlan(source).spans.filter { $0.kind == .marker }.map(\.range)
            #expect(actual == expected.map { [NSRange(location: offset + $0.range.location, length: $0.range.length)] } ?? [])
        }
        let italic = try NSRegularExpression(pattern: #"(?<!\*)\*(?!\s)[^*]+(?<!\s)\*(?!\*)"#)
        let emphasisCases = ["*x*", "**bold**", "***both***", "*x** *y*", "**x* then *y*",
                             "🙂*有字*", "* x*", "*x *", "*one\r\ntwo*", "*x\u{00a0}*", "*x\u{0301}*"]
        for source in emphasisCases {
            let expected = italic.matches(in: source, range: NSRange(location: 0, length: source.utf16.count)).map(\.range)
            let actual = MarkdownStylePlan(source).spans.filter { $0.kind == .italic }.map(\.range)
            #expect(actual == expected, Comment(rawValue: source))
        }
        let examples: [(source: String, ranges: [String], expected: String)] = [
            ("![~~alt~~](photo.png)", [], "<img src=\"photo.png\" alt=\"~~alt~~\">"),
            ("<https://example.com/~~p~~>", [], ">https://example.com/~~p~~</a>"),
            ("~~[la~~bel][ref]\n\n[ref]: /doc", [], "~~<a href=\"/doc\">la~~bel</a>"),
            ("~~[la~~bel](bad:foo)", ["~~[la~~"], "<del>la</del>bel"),
            ("[^id]: ~~known~~\n\nx[^id]", ["~~known~~"], "<del>known</del>"),
            ("a | b\n- | -\n``x`` | ~~y~~", ["~~y~~"], "<code>x</code></td><td style=\"text-align:left\"><del>y</del>"),
            ("<code>~~visible~~</code>", ["~~visible~~"], "<code><del>visible</del></code>"),
            ("![~~caption~~](i.png){#fig:one}", ["~~caption~~"], "Figure 1: <del>caption</del>")
        ]
        for (source, ranges, expected) in examples {
            let session = MarkdownEditorSession()
            let editor = session.loadTextView(text: "intro\r\n\r\n" + source)
            let revision: @MainActor () -> UInt64? = { session.structuredSourceRevision }
            session.styling.schedule(in: editor, sourceRevision: revision)
            await session.styling.flush()
            for replacement in ["中文🙂", "intro"] {
                let prior = (editor.string as NSString).range(of: "\r\n")
                let start = NSRange(location: 0, length: prior.location)
                editor.insertText(replacement, replacementRange: start)
                session.styling.schedule(in: editor, sourceRevision: revision)
                await session.styling.flush()
                let body = MarkdownRenderer().render(editor.string).body
                #expect(body.contains(expected), Comment(rawValue: body))
                let text = editor.string as NSString
                let expectedRanges = ranges.map { text.range(of: $0) }
                let actual = MarkdownRenderer.inlineSyntaxRanges(editor.string, checkingContext: true)
                #expect(actual.strike == expectedRanges)
                let storage = try #require(editor.textStorage)
                for u16 in 0..<storage.length {
                    let attribute = storage.attribute(.strikethroughStyle, at: u16, effectiveRange: nil)
                    #expect((attribute != nil) == expectedRanges.contains { NSLocationInRange(u16, $0) })
                }
                try compareFull(editor)
            }
        }

        let session = MarkdownEditorSession()
        let editor = try #require(session.loadTextView(text: "[label](url)") as? MarkdownSourceTextView)
        session.undoManager.groupsByEvent = false
        let selection = NSRange(location: 3, length: 3)
        editor.setSelectedRange(selection)
        session.undoManager.beginUndoGrouping()
        let acted = editor.performMarkdownAction(.strikethrough)
        session.undoManager.endUndoGrouping()
        #expect(acted && editor.string == "[la~~bel~~](url)")
        #expect(editor.selectedRange() == NSRange(location: 5, length: 3))
        session.undoManager.undo()
        #expect(editor.string == "[label](url)" && editor.selectedRange() == selection)
    }
}
