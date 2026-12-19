import AppKit
import MD2Core
import SwiftUI
import Testing
@testable import MD2App

@MainActor
struct EditorFindHighlightTests {
    @Test func opaqueFindColorsMeetWCAGContrastInBothAppearances() throws {
        func luminance(_ color: NSColor, in appearance: NSAppearance) throws -> CGFloat {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) }
            let rgb = try #require(resolved)
            #expect(rgb.alphaComponent == 1)
            func linear(_ c: CGFloat) -> CGFloat {
                c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent)
                + 0.0722 * linear(rgb.blueComponent)
        }

        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try #require(NSAppearance(named: name))
            for (style, foreground, background) in [
                ("normal", EditorFindHighlightStyle.normalForeground, EditorFindHighlightStyle.normalBackground),
                ("current", EditorFindHighlightStyle.currentForeground, EditorFindHighlightStyle.currentBackground)
            ] {
                let fg = try luminance(foreground, in: appearance)
                let bg = try luminance(background, in: appearance)
                let ratio = (max(fg, bg) + 0.05) / (min(fg, bg) + 0.05)
                #expect(ratio >= 4.5, "\(name.rawValue) \(style)")
                #expect((fg > bg) == (name == .darkAqua && style == "normal"))
            }
        }
    }

    private func expectNoHighlights(in layout: NSLayoutManager, length: Int) {
        for index in 0..<length {
            let attributes = layout.temporaryAttributes(atCharacterIndex: index, effectiveRange: nil)
            #expect(attributes[.foregroundColor] == nil, "stray foreground at \(index)")
            #expect(attributes[.backgroundColor] == nil, "stray background at \(index)")
        }
    }

    @Test func navigationAndClearingPreserveMarkdownStyles() throws {
        let source = "hit\n\n> hit\n\n[hit](url)\n\n`hit`"
        let session = MarkdownEditorSession()
        let view = session.loadTextView(text: source)
        let coordinator = MarkdownEditorView.Coordinator(text: .constant(source), session: session)
        MarkdownTextStyler.apply(to: view)
        let storage = try #require(view.textStorage)
        let layout = try #require(view.layoutManager)
        let original = NSAttributedString(attributedString: storage)
        let matches = TextSearch.matches(of: "hit", in: source)
        try #require(matches.count == 4)
        let quote = storage.attributes(at: matches[1].location, effectiveRange: nil)
        let link = storage.attributes(at: matches[2].location, effectiveRange: nil)
        let code = storage.attributes(at: matches[3].location, effectiveRange: nil)
        #expect(quote[.foregroundColor] as? NSColor == .secondaryLabelColor)
        #expect(link[.foregroundColor] as? NSColor == .linkColor)
        #expect(code[.backgroundColor] != nil)
        layout.addTemporaryAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, forCharacterRange: matches[2])

        coordinator.updateFind(query: "hit", in: view)
        coordinator.flushPendingFindRebuild(in: view)
        for current in matches.indices {
            if current > 0 { coordinator.navigateFind(forward: true, in: view) }
            for (index, match) in matches.enumerated() {
                let expected = index == current
                    ? (EditorFindHighlightStyle.currentForeground, EditorFindHighlightStyle.currentBackground)
                    : (EditorFindHighlightStyle.normalForeground, EditorFindHighlightStyle.normalBackground)
                for offset in match.location..<match.upperBound {
                    let attrs = layout.temporaryAttributes(atCharacterIndex: offset, effectiveRange: nil)
                    #expect(attrs[.foregroundColor] as? NSColor == expected.0)
                    #expect(attrs[.backgroundColor] as? NSColor == expected.1)
                }
            }
            #expect(storage.isEqual(to: original))
        }
        coordinator.setFindHighlightsVisible(false, in: view)
        expectNoHighlights(in: layout, length: storage.length)
        coordinator.setFindHighlightsVisible(true, in: view)
        #expect(layout.temporaryAttribute(.foregroundColor, atCharacterIndex: matches[3].location,
                                          effectiveRange: nil) as? NSColor == EditorFindHighlightStyle.currentForeground)
        coordinator.updateFind(query: "", in: view)
        coordinator.flushPendingFindRebuild(in: view)
        expectNoHighlights(in: layout, length: storage.length)
        #expect(layout.temporaryAttribute(.underlineStyle, atCharacterIndex: matches[2].location, effectiveRange: nil) != nil)
        #expect(storage.isEqual(to: original))
        #expect(!session.undoManager.canUndo)
    }

    @Test(arguments: [false, true])
    func closingAfterEditsInsideAMatchClearsFragments(rebuildFirst: Bool) throws {
        let source = "hit [hit](url)"
        let session = MarkdownEditorSession()
        let view = session.loadTextView(text: source)
        let layout = try #require(view.layoutManager)
        let coordinator = MarkdownEditorView.Coordinator(text: .constant(source), session: session)
        let host = NSScrollView()
        session.host(in: host, coordinator: coordinator)
        coordinator.updateFind(query: "hit", in: view)
        coordinator.flushPendingFindRebuild(in: view)
        view.insertText("X", replacementRange: NSRange(location: 1, length: 0))
        view.insertText("🙂", replacementRange: NSRange(location: 2, length: 0))
        coordinator.updateFind(query: "hit", in: view)
        if rebuildFirst { coordinator.flushPendingFindRebuild(in: view) }
        coordinator.setFindHighlightsVisible(false, in: view)
        coordinator.flushPendingFindRebuild(in: view)
        expectNoHighlights(in: layout, length: view.string.utf16.count)
    }

    @Test func reopeningFindDuringCompositionWaitsForCommittedText() throws {
        let source = "hit hit"
        let session = MarkdownEditorSession()
        let view = session.loadTextView(text: source)
        let layout = try #require(view.layoutManager)
        let coordinator = MarkdownEditorView.Coordinator(text: .constant(source), session: session)
        let host = NSScrollView()
        session.host(in: host, coordinator: coordinator)
        coordinator.updateFind(query: "hit", in: view)
        coordinator.flushPendingFindRebuild(in: view)
        coordinator.setFindHighlightsVisible(false, in: view)

        view.setMarkedText("abc", selectedRange: NSRange(location: 3, length: 0),
                           replacementRange: NSRange(location: 0, length: 3))
        try #require(view.hasMarkedText())
        coordinator.updateFind(query: "hit", in: view)
        coordinator.setFindHighlightsVisible(true, in: view)
        expectNoHighlights(in: layout, length: view.string.utf16.count)

        view.insertText("字", replacementRange: view.markedRange())
        coordinator.updateFind(query: "hit", in: view)
        coordinator.setFindHighlightsVisible(true, in: view)
        coordinator.flushPendingFindRebuild(in: view)
        #expect(view.string == "字 hit")
        #expect(layout.temporaryAttribute(.foregroundColor, atCharacterIndex: 2,
                                          effectiveRange: nil) as? NSColor == EditorFindHighlightStyle.currentForeground)
    }

    @Test func rehostingAfterReadClearsBothTemporaryColors() throws {
        let source = "hit hit"
        let session = MarkdownEditorSession()
        let view = session.loadTextView(text: source)
        let layout = try #require(view.layoutManager)
        let first = MarkdownEditorView.Coordinator(text: .constant(source), session: session)
        let write = NSScrollView()
        session.host(in: write, coordinator: first)
        first.updateFind(query: "hit", in: view)
        first.flushPendingFindRebuild(in: view)
        for index in [0, 4] {
            let attrs = layout.temporaryAttributes(atCharacterIndex: index, effectiveRange: nil)
            #expect(attrs[.foregroundColor] != nil && attrs[.backgroundColor] != nil)
        }
        // An outgoing host's debounced request must not repaint the retained view.
        first.updateFind(query: "it", in: view)
        MarkdownEditorView.dismantleNSView(write, coordinator: first)
        let next = MarkdownEditorView.Coordinator(text: .constant(source), session: session)
        let returned = NSScrollView()
        session.host(in: returned, coordinator: next)
        first.flushPendingFindRebuild(in: view)
        #expect(returned.documentView === view)
        expectNoHighlights(in: layout, length: source.utf16.count)
        #expect(!session.undoManager.canUndo)
    }
}

/// Regression guards for rebuilding find highlights after the *document* text
/// changes while the find bar is open. A text edit shifts or removes match
/// positions, so the previously-painted highlight ranges live in the old
/// coordinate space; the rebuild must repaint them at the new positions without
/// leaving a stale highlight or touching out-of-bounds ranges.
///
/// Runs headless (pattern from `MarkdownEditorIMERegressionTests`).
@MainActor
struct FindEditRebuildRegressionTests {
    private func makeTextView(_ string: String) -> NSTextView {
        let textView = NSTextView()
        textView.isRichText = false
        textView.string = string
        return textView
    }

    private func highlighted(_ textView: NSTextView, at index: Int) -> Bool {
        textView.layoutManager?
            .temporaryAttribute(.backgroundColor, atCharacterIndex: index, effectiveRange: nil) != nil
    }

    @Test func deletingTextBeforeAMatchRepaintsAtTheNewPosition() {
        var modelText = "xx aaa"
        let coordinator = MarkdownEditorView.Coordinator(
            text: Binding(get: { modelText }, set: { modelText = $0 })
        )
        let textView = makeTextView(modelText)

        coordinator.updateFind(query: "aaa", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)
        // "aaa" is at 3..<6.
        #expect(highlighted(textView, at: 3))

        // Delete "xx " (0..<3): the match moves to 0..<3.
        textView.string = "aaa"
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
        coordinator.updateFind(query: "aaa", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)

        #expect(textView.string == "aaa")
        // The match is now at 0..<3 and must be highlighted there; the rebuild
        // must not crash on the stale 3..<6 range from before the edit.
        #expect(highlighted(textView, at: 0))
    }

    @Test func insertingTextBeforeAMatchRepaintsAtTheShiftedPosition() {
        var modelText = "aaa bbb"
        let coordinator = MarkdownEditorView.Coordinator(
            text: Binding(get: { modelText }, set: { modelText = $0 })
        )
        let textView = makeTextView(modelText)

        coordinator.updateFind(query: "bbb", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)
        // "bbb" is at 4..<7.
        #expect(highlighted(textView, at: 4))

        // Insert "x" at 0: "bbb" shifts to 5..<8.
        textView.string = "xaaa bbb"
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
        coordinator.updateFind(query: "bbb", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)

        #expect(highlighted(textView, at: 5))
    }

    @Test func shiftingEditDoesNotTruncateANonCurrentMatchHighlight() {
        var modelText = "xabc"
        let coordinator = MarkdownEditorView.Coordinator(
            text: Binding(get: { modelText }, set: { modelText = $0 })
        )
        let textView = makeTextView(modelText)

        coordinator.updateFind(query: "abc", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)
        // The current match "abc" at 1..<4 is highlighted (orange).
        #expect(highlighted(textView, at: 1))

        // Edit the document so "abc" appears at 0..<3 and 3..<6. The old painted
        // current range (1..<4) lives in the previous coordinate space; the
        // rebuild must not let its stale coordinates wipe the second match's
        // freshly painted highlight.
        textView.string = "abcabc"
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
        coordinator.updateFind(query: "abc", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)

        #expect(textView.string == "abcabc")
        for index in 0..<6 {
            #expect(highlighted(textView, at: index), "match highlight missing at index \(index)")
        }
    }

    private func background(_ textView: NSTextView, at index: Int) -> NSColor? {
        textView.layoutManager?
            .temporaryAttribute(.backgroundColor, atCharacterIndex: index, effectiveRange: nil) as? NSColor
    }

    @Test func editingUnderAnOpenFindBarDoesNotJumpTheCaretToTheNextMatch() {
        var modelText = "abc abc abc"
        let coordinator = MarkdownEditorView.Coordinator(
            text: Binding(get: { modelText }, set: { modelText = $0 })
        )
        let textView = makeTextView(modelText)

        coordinator.updateFind(query: "abc", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)
        // Reveal places a collapsed caret at the end of the first match (3).
        #expect(textView.selectedRange() == NSRange(location: 3, length: 0))

        // The user deletes the trailing "c" of the first match: the caret moves
        // to 2. The rebuild must re-index (the first match is gone) without
        // stealing the caret — it must not jump to the end of the next match (6).
        textView.string = "ab abc abc"
        textView.setSelectedRange(NSRange(location: 2, length: 0))
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
        coordinator.updateFind(query: "abc", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)

        #expect(textView.selectedRange() == NSRange(location: 2, length: 0),
                "editing under an open find bar must not jump the caret to the next match")
        // The new match set is repainted at the shifted positions.
        #expect(highlighted(textView, at: 3))
        #expect(highlighted(textView, at: 7))
    }

    @Test func anEditSupersedesAPendingQueryChangeReveal() {
        var modelText = "abc abc"
        let coordinator = MarkdownEditorView.Coordinator(
            text: Binding(get: { modelText }, set: { modelText = $0 })
        )
        let textView = makeTextView(modelText)

        coordinator.updateFind(query: "abc", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)
        #expect(textView.selectedRange() == NSRange(location: 3, length: 0))

        // User types "ab": a rebuild is scheduled that would reveal match 1 of
        // "ab". Before the debounce fires, they click into the editor and edit —
        // a document edit supersedes the pending reveal.
        coordinator.updateFind(query: "ab", in: textView)
        textView.string = "abx abc"
        textView.setSelectedRange(NSRange(location: 3, length: 0))
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
        coordinator.updateFind(query: "ab", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)

        #expect(textView.selectedRange() == NSRange(location: 3, length: 0),
                "an edit after a pending query change must suppress the reveal")
    }

    @Test func anEditThatCreatesAMatchAtTheCaretPromotesItToTheCurrentMatch() {
        var modelText = "abc"
        let coordinator = MarkdownEditorView.Coordinator(
            text: Binding(get: { modelText }, set: { modelText = $0 })
        )
        let textView = makeTextView(modelText)

        coordinator.updateFind(query: "abc", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)

        // Insert " abc" at the caret so a new match 4..<7 ends exactly at the
        // caret (7).
        textView.string = "abc abc"
        textView.setSelectedRange(NSRange(location: 7, length: 0))
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
        coordinator.updateFind(query: "abc", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)

        #expect(textView.selectedRange() == NSRange(location: 7, length: 0),
                "promotion must not move the caret")
        // The new match at 4..<7 is promoted to current (orange); the original
        // match at 0..<3 falls back to the normal highlight.
        #expect(background(textView, at: 4) == EditorFindHighlightStyle.currentBackground)
        #expect(background(textView, at: 0) == EditorFindHighlightStyle.normalBackground)
    }

    @Test func anEditAwayFromAnyMatchKeepsPositionSemanticsWithoutMovingTheCaret() {
        var modelText = "abc abc"
        let coordinator = MarkdownEditorView.Coordinator(
            text: Binding(get: { modelText }, set: { modelText = $0 })
        )
        let textView = makeTextView(modelText)

        coordinator.updateFind(query: "abc", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)

        // Insert "x" inside the first match: the caret (2) is no longer on any
        // "abc" match, so there is nothing to promote.
        textView.string = "axbc abc"
        textView.setSelectedRange(NSRange(location: 2, length: 0))
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
        coordinator.updateFind(query: "abc", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)

        #expect(textView.selectedRange() == NSRange(location: 2, length: 0))
        // The surviving match (5..<8) keeps position-based current semantics.
        #expect(background(textView, at: 5) == EditorFindHighlightStyle.currentBackground)
    }

    @Test func replaceStillRevealsTheNextMatch() {
        var modelText = "abc abc"
        let coordinator = MarkdownEditorView.Coordinator(
            text: Binding(get: { modelText }, set: { modelText = $0 })
        )
        let textView = makeTextView(modelText)

        coordinator.updateFind(query: "abc", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)
        coordinator.replace(.current, replacement: "xyz", in: textView)

        // "xyz abc": the next match is at 4..<7, revealed with a collapsed caret
        // at 7.
        #expect(textView.string == "xyz abc")
        #expect(textView.selectedRange() == NSRange(location: 7, length: 0))
    }

    @Test func replaceAllStillRevealsTheFirstMatchWhenMatchesRemain() {
        var modelText = "ab ab"
        let coordinator = MarkdownEditorView.Coordinator(
            text: Binding(get: { modelText }, set: { modelText = $0 })
        )
        let textView = makeTextView(modelText)

        coordinator.updateFind(query: "ab", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)
        // The replacement still contains the query, so matches remain after the
        // replace-all and the rebuild reveals the first one.
        coordinator.replace(.all, replacement: "abc", in: textView)

        #expect(textView.string == "abc abc")
        #expect(textView.selectedRange() == NSRange(location: 2, length: 0))
    }

    @Test func externalTextReplacementReindexesWithoutYankingTheCaret() {
        var modelText = "abc abc"
        let coordinator = MarkdownEditorView.Coordinator(
            text: Binding(get: { modelText }, set: { modelText = $0 })
        )
        let textView = makeTextView(modelText)

        coordinator.updateFind(query: "abc", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)

        // Simulate the reload path: replace the string and clamp the selection.
        textView.string = "abc xyz abc"
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        coordinator.noteExternalTextChange()
        coordinator.updateFind(query: "abc", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)

        // Highlights repaint at the new coordinates; the caret is not yanked.
        #expect(highlighted(textView, at: 0))
        #expect(highlighted(textView, at: 8))
        #expect(textView.selectedRange() == NSRange(location: 0, length: 0))
    }

    @Test func returnInTheQueryFieldRunsTheSearchButNeverAdvances() {
        var modelText = "abc abc"
        let coordinator = MarkdownEditorView.Coordinator(
            text: Binding(get: { modelText }, set: { modelText = $0 })
        )
        let textView = makeTextView(modelText)

        coordinator.updateFind(query: "abc", in: textView)
        coordinator.flushPendingFindRebuild(in: textView)
        coordinator.navigateFind(forward: true, in: textView) // now on the second match
        #expect(textView.selectedRange() == NSRange(location: 7, length: 0))

        // Return in the query field routes to `.search`, which flushes any
        // pending rebuild but never advances to the next match.
        coordinator.handleFindNavigation(.search, in: textView)
        coordinator.handleFindNavigation(.search, in: textView)
        #expect(textView.selectedRange() == NSRange(location: 7, length: 0),
                "Return must not advance to the next match")
    }
}
