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
        let label = #"[show \[literal](url)"#
        #expect(matches(.link, in: label) == [label])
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

    @Test func discardMatchesWithDelimitersInsideCode() {
        for (kind, source, valid) in [
            (MarkdownStylePlan.Kind.bold, "**a `b**` **real**", "**real**"),
            (.italic, "*a `b*` *real*", "*real*"),
            (.strike, "~~a `b~~` ~~real~~", "~~real~~"),
            (.strike, "`~~a` b~~ ~~real~~", "~~real~~"),
            (.link, "`[` [real](ok)", "[real](ok)"),
            (.link, "`[a` b](url) [real](ok)", "[real](ok)"),
            (.link, "[a `b](url)` [real](ok)", "[real](ok)"),
            (.link, "[`a` `b](u`rl) [real](ok)", "[real](ok)"),
            (.link, "[a](u`rl)` [real](ok)", "[real](ok)")
        ] {
            #expect(matches(kind, in: source) == [valid], "\(source)")
        }
    }

    @Test(arguments: ["\n\n", "\r\n \t\r\n", "\r\r", "\u{2028}\u{2028}", "\n```\ncode\n```\n"])
    func strikesAndLinksStopAtParagraphBoundaries(_ gap: String) {
        #expect(matches(.strike, in: "~~a\(gap)b~~ ~~real~~") == ["~~real~~"])
        #expect(matches(.link, in: "[a\(gap)b](url) [real](ok)") == ["[real](ok)"])
        #expect(matches(.link, in: "[unfinished\(gap)[real](ok)") == ["[real](ok)"])
    }

    @Test func softBreaksInLabelsAndPaddedStrikeSelectionsRemainValid() {
        #expect(matches(.link, in: "[a\nb](url)") == ["[a\nb](url)"])
        #expect(matches(.strike, in: "~~ ~~ ~~old ~~ ~~ text ~~") == ["~~ ~~", "~~old ~~", "~~ text ~~"])
    }

    @Test @MainActor func outerStylesComposeWithLiteralInlineCode() throws {
        let cases: [(MarkdownStylePlan.Kind, String, String)] = [
            (.bold, "**Call `foo()` first**", "`foo()`"),
            (.bold, "**a `b**` c**", "`b**`"),
            (.bold, "__a `b` c__", "`b`"),
            (.italic, "*see `bar`*", "`bar`"),
            (.italic, "*a `b` c*", "`b`"),
            (.italic, "_a `b` c_", "`b`"),
            (.strike, "~~deprecated `oldAPI`~~", "`oldAPI`"),
            (.strike, "~~use `x~~y` first~~", "`x~~y`"),
            (.link, "[`ExportProfile`](url)", "`ExportProfile`"),
            (.link, "[`arr[0]`](url)", "`arr[0]`"),
            (.link, #"[show \[literal `v`](url)"#, "`v`"),
            (.link, "[a `b`](url)", "`b`")
        ]
        let view = NSTextView()
        let storage = try #require(view.textStorage)
        for (kind, source, code) in cases {
            #expect(matches(kind, in: source) == [source])
            #expect(matches(.inlineCode, in: source) == [code])
            view.string = source
            MarkdownTextStyler.apply(to: view)
            let literal = (source as NSString).range(of: code)
            for index in 0..<storage.length {
                let inside = NSLocationInRange(index, literal)
                let attrs = storage.attributes(at: index, effectiveRange: nil)
                let font = try #require(attrs[.font] as? NSFont)
                let traits = NSFontManager.shared.traits(of: font)
                #expect(font.isFixedPitch == inside)
                #expect((attrs[.backgroundColor] != nil) == inside)
                #expect(traits.contains(.boldFontMask) == (kind == .bold))
                if !inside { #expect(traits.contains(.italicFontMask) == (kind == .italic)) }
                #expect((attrs[.strikethroughStyle] != nil) == (kind == .strike))
                #expect(attrs[.foregroundColor] as? NSColor == (kind == .link ? .linkColor : .labelColor))
            }
        }
    }

    @Test func emphasisSkipsIneligibleOpenersAndDiscardsUnclosedInnerRuns() {
        for source in ["**bold _unclosed bold**", "__bold *unclosed bold__"] {
            #expect(matches(.bold, in: source) == [source])
            #expect(matches(.italic, in: source + " tail_ tail*").isEmpty)
        }
        let italic = "*italic _unclosed italic*"
        #expect(matches(.italic, in: italic) == [italic])
        // The inner double star is ruled out by the rule of three.
        #expect(matches(.italic, in: "*outer **inner*x") == ["*outer **inner*"])
        #expect(matches(.italic, in: "*outer a**b*") == ["*outer a**b*"])
        #expect(matches(.italic, in: "***one** two*") == ["***one** two*"])
    }

    @Test func repeatedMismatchesDoNotHideLaterEligibleOpeners() {
        let prefix = String(repeating: "_a x* ", count: 10_000)
        #expect(matches(.bold, in: prefix + "**new _inner end**") == ["**new _inner end**"])
    }

    @Test func intrawordUnderscoresRecognizeSupplementaryScalars() {
        for source in ["𠀀_a_𠀀", "𠀀_a_", "_a_𐐀", "𠀀__a__𠀀"] {
            #expect(matches(.italic, in: source).isEmpty)
            #expect(matches(.bold, in: source).isEmpty)
        }
        #expect(matches(.italic, in: "🙂_a_🙂") == ["_a_"])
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

    @Test(arguments: [("# ", ""), ("**Call [", "](url) first**")]) @MainActor
    func chunkedStylingMatchesFullStylingInsideEmphasisAndCode(_ prefix: String, _ suffix: String) async throws {
        let view = NSTextView()
        view.string = prefix + String(repeating: "a", count: 8_184) + " ***粗斜体*** `` `x` "
            + String(repeating: "b", count: 8_200) + " ``" + suffix + "\n正文"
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
        let attrs = storage.attributes(at: 16_384, effectiveRange: nil)
        let font = try #require(attrs[.font] as? NSFont)
        #expect(font.isFixedPitch && NSFontManager.shared.traits(of: font).contains(.boldFontMask))
        #expect(attrs[.backgroundColor] != nil)
        #expect(attrs[.foregroundColor] as? NSColor == (prefix == "# " ? .labelColor : .linkColor))
    }

    @Test @MainActor func changedRangeMatchesFreshStylingAcrossDelimiterEdits() throws {
        let view = NSTextView()
        view.string = "# **a *b* c** `code`\r\n\r\n**one\r\ntwo**\r\n\r\n`` `x` `` [ok](url)\n\n"
            + "**Call\r\n[`foo()`](url) first**\n~~deprecated `oldAPI`~~\n\nend"
        let storage = try #require(view.textStorage)
        MarkdownTextStyler.apply(to: view)
        for (before, after) in [("# ", "###### "), ("*b*", "🙂"), ("one\r\n", "one\r\n \t\r\n"),
                                ("`` `x` ``", "`` `x` `"), ("two**", "two\\**"), ("`code`", "***both***"),
                                ("first**", "first"), ("first", "first**"), ("foo()", "🙂"),
                                ("`🙂`](url)", "`🙂](url)`"), ("oldAPI`~~", "oldAPI~~`")] {
            let old = MarkdownStylePlan(view.string)
            let edit = (view.string as NSString).range(of: before)
            try #require(edit.location != NSNotFound)
            storage.replaceCharacters(in: edit, with: after)
            let plan = MarkdownStylePlan(view.string)
            let changed = plan.changedRange(from: old)
            #expect(changed.length < storage.length)
            MarkdownTextStyler.apply(plan, range: changed, to: view)
            if before == "first**" || before == "first" {
                let position = (view.string as NSString).range(of: "foo()").location
                let font = try #require(storage.attribute(.font, at: position, effectiveRange: nil) as? NSFont)
                #expect(font.isFixedPitch)
                #expect(NSFontManager.shared.traits(of: font).contains(.boldFontMask) == (after == "first**"))
            }
            let reference = NSTextView()
            reference.string = view.string
            MarkdownTextStyler.apply(to: reference)
            #expect(storage.isEqual(to: try #require(reference.textStorage)))
        }
    }
}
