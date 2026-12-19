import AppKit
import Testing
@testable import MD2App
@testable import MD2Core

struct MarkdownTextStylerTests {
    private func matches(_ kind: MarkdownStylePlan.Kind, in source: String) -> [String] {
        MarkdownStylePlan(source).spans.filter { $0.kind == kind }.map { (source as NSString).substring(with: $0.range) }
    }

    @Test(arguments: ["\n", "\r\n", "\r"])
    func softBreaksAreAllowedButBlankLinesEndOpenDelimiters(_ newline: String) {
        let delimiters: [(String, MarkdownStylePlan.Kind)] = [
            ("*", .italic), ("**", .bold), ("_", .italic), ("__", .bold), ("`", .inlineCode), ("``", .inlineCode)
        ]
        for (delimiter, kind) in delimiters {
            let soft = "\(delimiter)中文🙂\(newline)continued\(delimiter)"
            #expect(matches(kind, in: soft) == [soft])
            for gap in ["", " \t "] {
                let open = "\(delimiter)unfinished\(newline)\(gap)\(newline)plain\(delimiter)"
                #expect(matches(kind, in: open).isEmpty)
                #expect(matches(kind, in: open + newline + newline + soft) == [soft])
            }
        }
    }

    @Test func escapesProtectBothEndsAndEvenBackslashesLeaveDelimitersActive() {
        let source = #"\*literal\* \**literal\** \_literal\_ \__literal\__ \\**real** *a\*b* _also_ snake_case_name"#
        #expect(matches(.bold, in: source) == ["**real**"])
        #expect(matches(.italic, in: source) == [#"*a\*b*"#, "_also_"])
        #expect(matches(.bold, in: #"**unclosed\**"#).isEmpty)
        #expect(matches(.italic, in: #"*unclosed\*"#).isEmpty)
    }

    @Test func codePairsOnlyEqualMaximalRunsOutsideFences() throws {
        let source = "🙂 ``unmatched `ok`\n\n````\n``a``\n````\nnext ``` a `` b ` c ```"
        #expect(matches(.inlineCode, in: source) == ["`ok`", "``` a `` b ` c ```"])
        for content in ["`leading", "a``b", "```end", "中文🙂`"] {
            let edit = try #require(MarkdownEditing.edit(content, selection: NSRange(location: 0, length: content.utf16.count),
                                                        action: .inlineCode))
            #expect(matches(.inlineCode, in: edit.replacement) == [edit.replacement])
        }
    }

    @Test func discardEntireMatchesThatEnterOrSurroundCode() {
        for (kind, source, valid) in [
            (MarkdownStylePlan.Kind.bold, "**a `b**` **real**", "**real**"),
            (.italic, "*a `b*` *real*", "*real*"),
            (.bold, "__a `b` c__ __real__", "__real__"),
            (.strike, "~~a `b~~` ~~real~~", "~~real~~"),
            (.link, "[a `b`](url) [real](ok)", "[real](ok)")
        ] {
            #expect(matches(kind, in: source) == [valid])
        }
    }

    @Test @MainActor func headingsAndTypingAttributesKeepNestedStyles() throws {
        let view = MarkdownSourceTextView()
        view.isRichText = false
        view.string = "# H1 **bold** *italic* `code`\n## H2\n### H3\n#### H4\n##### H5\n###### H6"
        let storage = try #require(view.textStorage)
        let sizes: [(String, CGFloat)] = [("H1", 27), ("H2", 24), ("H3", 21), ("H4", 18), ("H5", 17), ("H6", 16),
                                          ("bold", 27), ("italic", 27), ("code", 27 * 0.9375)]
        for scale: CGFloat in [1, 1.25] {
            view.typography.zoom = scale
            MarkdownTextStyler.apply(to: view)
            for (token, size) in sizes {
                let position = (view.string as NSString).range(of: token).location
                let attrs = storage.attributes(at: position, effectiveRange: nil)
                let font = try #require(attrs[.font] as? NSFont)
                let traits = NSFontManager.shared.traits(of: font)
                let expected = size * scale
                #expect(font.pointSize == expected)
                #expect(traits.contains(.boldFontMask))
                #expect(traits.contains(.italicFontMask) == (token == "italic"))
                #expect(font.isFixedPitch == (token == "code"))
                #expect(attrs[.foregroundColor] as? NSColor == (token == "H6" ? .secondaryLabelColor : .labelColor))
                view.setSelectedRange(NSRange(location: position, length: 0))
                MarkdownTextStyler.synchronizeTypingAttributes(in: view)
                #expect(view.typingAttributes[.font] as? NSFont == font)
                #expect(view.typingAttributes[.foregroundColor] as? NSColor == attrs[.foregroundColor] as? NSColor)
            }
        }
    }

    @Test @MainActor func emphasisComposesOnlyOnTheOverlap() throws {
        let view = NSTextView()
        view.string = "***bold italic*** **a *b* c** *x **y** z* ___both___ **外*内*外**"
        MarkdownTextStyler.apply(to: view)
        let storage = try #require(view.textStorage)
        for token in ["bold italic", "a ", "b*", " c", "x ", "y", " z", "both", "内"] {
            let position = (view.string as NSString).range(of: token).location
            let font = try #require(storage.attribute(.font, at: position, effectiveRange: nil) as? NSFont)
            let traits = NSFontManager.shared.traits(of: font)
            #expect(traits.contains(.boldFontMask) == (token != "x " && token != " z"))
            #expect(traits.contains(.italicFontMask) == (token != "a " && token != " c"))
        }
    }

    @Test @MainActor func headingLineEndInheritsCodeFontUntilCompositionStarts() throws {
        let view = NSTextView()
        view.isRichText = false
        view.string = "## `name`\r\n正文"
        view.setSelectedRange(NSRange(location: "## `name`".utf16.count, length: 0))
        MarkdownTextStyler.apply(to: view)
        let font = try #require(view.typingAttributes[.font] as? NSFont)
        #expect(font.isFixedPitch && font.pointSize == 22.5)
        #expect(NSFontManager.shared.traits(of: font).contains(.boldFontMask))

        view.setMarkedText("wubi", selectedRange: NSRange(location: 4, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        let marked = view.markedRange()
        let storage = try #require(view.textStorage)
        let provisional = NSFont.systemFont(ofSize: 31)
        storage.addAttribute(.font, value: provisional, range: marked)
        let typing = view.typingAttributes[.font] as? NSFont
        MarkdownTextStyler.synchronizeTypingAttributes(in: view)
        MarkdownTextStyler.apply(to: view)
        #expect(view.hasMarkedText() && view.markedRange() == marked)
        #expect(storage.attribute(.font, at: marked.location, effectiveRange: nil) as? NSFont == provisional)
        #expect(view.typingAttributes[.font] as? NSFont == typing)
    }

    @Test @MainActor func inlineCodeIsLiteralIncludingDelimiters() throws {
        let literals = ["`**kwargs`", "`a * b * c`", "`__init__`", "`[a](b)`", "`` `a` ``", "`*x*`"]
        let view = NSTextView()
        view.string = literals.joined(separator: " ") + " ~~a `b~~`"
        MarkdownTextStyler.apply(to: view)
        let storage = try #require(view.textStorage)
        let expected = literals + ["`b~~`"]
        #expect(matches(.inlineCode, in: view.string) == expected)
        for literal in expected {
            let range = (view.string as NSString).range(of: literal)
            for index in range.location..<NSMaxRange(range) {
                let attrs = storage.attributes(at: index, effectiveRange: nil)
                let font = try #require(attrs[.font] as? NSFont)
                #expect(font.isFixedPitch && font.pointSize == 15)
                #expect(attrs[.backgroundColor] != nil)
                #expect(attrs[.foregroundColor] as? NSColor == .labelColor)
                #expect(attrs[.strikethroughStyle] == nil)
            }
        }
    }

    @Test @MainActor func chunkedHeadingMatchesFullStylingInsideEmphasisAndCode() async throws {
        let view = NSTextView()
        view.string = "# " + String(repeating: "a", count: 8_184) + " ***粗斜体*** `` `x` "
            + String(repeating: "b", count: 8_200) + " ``\n正文"
        let controller = MarkdownStylingController()
        var applications = 0
        controller.schedule(in: view, didApply: { applications += 1 })
        await controller.flush()
        #expect(applications == 3)
        let reference = NSTextView()
        reference.string = view.string
        MarkdownTextStyler.apply(to: reference)
        let storage = try #require(view.textStorage)
        #expect(storage.isEqual(to: try #require(reference.textStorage)))
    }

    @Test @MainActor func changedRangeMatchesFreshStylingAcrossDelimiterEdits() throws {
        let view = NSTextView()
        view.string = "# **a *b* c** `code`\r\n\r\n**one\r\ntwo**\r\n\r\n`` `x` `` [ok](url)\n\nend"
        let storage = try #require(view.textStorage)
        MarkdownTextStyler.apply(to: view)
        for (before, after) in [("# ", "###### "), ("*b*", "🙂"), ("one\r\n", "one\r\n \t\r\n"),
                                ("`` `x` ``", "`` `x` `"), ("two**", "two\\**"), ("`code`", "***both***")] {
            let old = MarkdownStylePlan(view.string)
            let edit = (view.string as NSString).range(of: before)
            try #require(edit.location != NSNotFound)
            storage.replaceCharacters(in: edit, with: after)
            let plan = MarkdownStylePlan(view.string)
            let changed = plan.changedRange(from: old)
            #expect(changed.length < storage.length)
            MarkdownTextStyler.apply(plan, range: changed, to: view)
            let reference = NSTextView()
            reference.string = view.string
            MarkdownTextStyler.apply(to: reference)
            #expect(storage.isEqual(to: try #require(reference.textStorage)))
        }
    }
}
