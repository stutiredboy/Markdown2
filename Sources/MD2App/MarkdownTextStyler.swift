import AppKit
import MD2Core

/// Parsing runs on a serial background actor. AppKit only receives the changed
/// attribute range; no full-document regex pass is on the keystroke path.
struct MarkdownStylePlan: Sendable {
    enum Kind: Int, Sendable { case code, heading1, heading2, heading3, heading4, heading5, heading6, quote, marker, inlineCode, bold, italic, link, codeText, strike }
    struct Span: Hashable, Sendable { let range: NSRange; let kind: Kind }
    let text: String
    let spans: [Span]
    private let passes: [Range<Int>]

    private static let marker = try! NSRegularExpression(pattern: #"^\s*(?:[-*+][ \t]+(?:\[[ xX]\](?:[ \t]+|$))?|[0-9]{1,9}[.)][ \t]+)"#)
    // A pair after a space and before a word opens the next strike. Keep
    // padded selections and the editor's empty "~~ ~~" placeholder valid.
    private static let strike = try! NSRegularExpression(pattern: #"(?<![\\~])~~(?!~)[^\v~]+(?:(?<!\s)~~(?!~)|~~(?!\S))"#)
    private static let link = try! NSRegularExpression(pattern: MarkdownLinkSyntax.inlineLinkPattern(input: .rawSource))

    init(_ text: String) {
        self.text = text
        var spans: [Span] = []
        var activeFence: MarkdownFence?
        // TextKit consumes UTF-16. Walk those offsets directly, without
        // converting Swift indices or compiling regexes for each source line.
        let source = text as NSString
        var inline = InlineStyles(text)
        var start = 0
        while start < source.length {
            var end = 0, contentsEnd = 0
            source.getLineStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: start, length: 0))
            defer { start = end }
            let range = NSRange(location: start, length: contentsEnd - start)
            let line = range.length == 0 ? "" : source.substring(with: range)
            let first = line.unicodeScalars.first { !CharacterSet.whitespaces.contains($0) }
            if activeFence == nil && first == nil {
                inline.finishParagraph(at: start)
                continue
            }
            if activeFence != nil || first == "`" || first == "~" {
                let opening = activeFence == nil ? MarkdownFence.opening(in: line) : nil
                if activeFence != nil || opening != nil {
                    if let fence = activeFence {
                        if first == fence.marker.unicodeScalars.first, fence.isClosed(by: line) { activeFence = nil }
                    } else {
                        inline.finishParagraph(at: start)
                        activeFence = opening
                    }
                    // Shorter first keeps both starts and ends monotone.
                    spans.append(Span(range: range, kind: .codeText))
                    spans.append(Span(range: NSRange(location: start, length: end - start), kind: .code))
                    continue
                }
            }
            inline.scanLine(range)
            if first == "#" {
                let leading = line.drop { $0 == " " || $0 == "\t" }
                let level = leading.prefix { $0 == "#" }.count
                if (1...6).contains(level), leading.dropFirst(level).first == " " {
                    spans.append(Span(range: range, kind: Kind(rawValue: level)!))
                }
            } else if first == ">" {
                spans.append(Span(range: range, kind: .quote))
            } else if let first, first == "-" || first == "*" || first == "+" || (48...57).contains(first.value),
                      let marker = Self.marker.firstMatch(in: line, range: NSRange(location: 0, length: range.length)) {
                spans.append(Span(range: NSRange(location: start, length: marker.range.length), kind: .marker))
            }
        }
        inline.finishParagraph(at: source.length)
        let codeRanges = spans.compactMap { $0.kind == .code ? $0.range : nil }
        var passes = [spans.indices]

        // No inline style may cross a fenced block.
        func appendPass(_ kind: Kind, _ ranges: [NSRange]) {
            let first = spans.count
            var blocks = codeRanges[...]
            for range in ranges {
                while let block = blocks.first, NSMaxRange(block) <= range.location { blocks.removeFirst() }
                if let block = blocks.first, NSIntersectionRange(block, range).length > 0 { continue }
                spans.append(Span(range: range, kind: kind))
            }
            passes.append(first..<spans.count)
        }
        appendPass(.bold, inline.bold)
        appendPass(.italic, inline.italic)
        appendPass(.inlineCode, inline.code)
        appendPass(.strike, inline.strikes)
        appendPass(.link, inline.links)
        self.spans = spans
        self.passes = passes
    }

    /// Hold delimiter runs only until the next blank line or fence. Soft line
    /// breaks remain part of the source ranges, including both units of CRLF.
    private struct InlineStyles {
        private var units: [UInt16]
        var code: [NSRange] = [], bold: [NSRange] = [], italic: [NSRange] = []
        var strikes: [NSRange] = [], links: [NSRange] = []
        private var hasTilde = false, hasBracket = false
        private var paragraphStart: Int?
        private var runs: [(range: NSRange, closer: Int?)] = []
        private var lastTickByWidth: [Int: Int] = [:]

        init(_ text: String) { units = Array(text.utf16) }

        mutating func scanLine(_ line: NSRange) {
            if paragraphStart == nil { paragraphStart = line.location }
            var cursor = line.location
            while cursor < NSMaxRange(line) {
                let marker = units[cursor]
                let start = cursor
                cursor += 1
                // Detect optional passes here to avoid walking the editor's
                // NSString-backed text again as UTF-8 on every edit.
                switch marker {
                case 126: hasTilde = true; continue
                case 91: hasBracket = true; continue
                case 96, 42, 95: break // ` * _
                default: continue
                }
                while cursor < NSMaxRange(line), units[cursor] == marker { cursor += 1 }
                let range = NSRange(location: start, length: cursor - start)
                // Link each maximal backtick run to its next equal-width run.
                // Even an unmatched opener never has to search the suffix.
                if marker == 96, let previous = lastTickByWidth.updateValue(runs.count, forKey: range.length) {
                    runs[previous].closer = runs.count
                }
                runs.append((range, nil))
            }
        }

        mutating func finishParagraph(at end: Int) {
            guard let start = paragraphStart else { return }
            paragraphStart = nil
            guard !runs.isEmpty || hasTilde || hasBracket else { return }
            let firstCode = code.count
            var openers = EmphasisOpeners()
            var index = 0
            while index < runs.count {
                let (run, closer) = runs[index]
                index += 1
                guard !isEscaped(at: run.location) else { continue }
                if let closer {
                    code.append(NSUnionRange(run, runs[closer].range))
                    // Only delimiters inside the code span are literal.
                    index = closer + 1
                } else if units[run.location] != 96 {
                    matchEmphasis(run, openers: &openers)
                }
            }
            runs.removeAll(keepingCapacity: true)
            lastTickByWidth.removeAll()
            if hasTilde || hasBracket {
                matchStrikesAndLinks(in: start..<end, firstCode: firstCode)
                hasTilde = false
                hasBracket = false
            }
        }

        private mutating func matchStrikesAndLinks(in paragraph: Range<Int>, firstCode: Int) {
            // Hide only syntax characters in the scratch buffer, preserving UTF-16
            // offsets. A literal ']' or '~' must not end a real label or strike.
            for literal in code[firstCode...] {
                for offset in literal.location..<NSMaxRange(literal) {
                    switch units[offset] {
                    case 40, 41, 91, 93, 126: units[offset] = 96 // ( ) [ ] ~
                    default: break
                    }
                }
            }
            let text = String(decoding: units[paragraph], as: UTF16.self)
            let base = paragraph.lowerBound
            if hasTilde {
                for match in MarkdownStylePlan.strike.matches(in: text, range: NSRange(location: 0, length: paragraph.count)) {
                    strikes.append(NSRange(location: base + match.range.location, length: match.range.length))
                }
            }
            guard hasBracket else { return }
            for candidate in MarkdownLinkSyntax.candidateRanges(in: text) {
                guard let match = MarkdownStylePlan.link.firstMatch(in: text, options: .anchored, range: candidate) else { continue }
                // An unfinished '[' before code must not steal the next link.
                let label = (base + candidate.location)..<(base + NSMaxRange(match.range(at: 1)))
                guard let opening = label.last(where: { units[$0] == 91 && !isEscaped(at: $0) }),
                      opening + 1 < label.upperBound else { continue }
                links.append(NSRange(opening..<(base + NSMaxRange(match.range))))
            }
        }

        private func isEscaped(at index: Int) -> Bool {
            var start = index
            while start > 0, units[start - 1] == 92 { start -= 1 }
            return !(index - start).isMultiple(of: 2)
        }

        private func scalar(at index: Int) -> Unicode.Scalar? {
            guard units.indices.contains(index) else { return nil }
            if let scalar = Unicode.Scalar(units[index]) { return scalar }
            // String.utf16 is well formed. Either adjacent unit can be the
            // one we encounter first when looking around an ASCII delimiter.
            let lead = UTF16.isTrailSurrogate(units[index]) ? index - 1 : index
            return Unicode.Scalar(CFStringGetLongCharacterForSurrogatePair(units[lead], units[lead + 1]))
        }

        private struct EmphasisOpeners {
            private struct Search: Hashable {
                let marker: UInt16
                let remainder: Int
                let canOpen: Bool
            }
            private var lowerBounds: [Search: Int] = [:]
            private var runs: [(range: NSRange, marker: UInt16, canClose: Bool)] = []

            mutating func push(_ range: NSRange, marker: UInt16, canClose: Bool) {
                runs.append((range, marker, canClose))
            }

            mutating func consume(marker: UInt16, length: Int, canOpen: Bool) -> NSRange? {
                guard !runs.isEmpty else { return nil }
                // Equivalent closers need not rescan a prefix that already failed.
                let search = Search(marker: marker, remainder: length % 3, canOpen: canOpen)
                let lower = lowerBounds[search] ?? 0
                guard let index = runs[lower...].lastIndex(where: { opener in
                    guard opener.marker == marker else { return false }
                    // Rule of three when either run can both open and close.
                    return !(canOpen || opener.canClose) || opener.range.length.isMultiple(of: 3)
                        || !(opener.range.length + length).isMultiple(of: 3)
                }) else {
                    lowerBounds[search] = runs.count
                    return nil
                }
                // Discard unmatched inner runs. A partially consumed opener
                // may return at this index with a different length.
                runs.removeSubrange((index + 1)...)
                let width = min(runs[index].range.length, length)
                runs[index].range.length -= width
                let consumed = NSRange(location: NSMaxRange(runs[index].range), length: width)
                if runs[index].range.length == 0 { runs.removeLast() }
                for (key, bound) in lowerBounds where bound > index { lowerBounds[key] = index }
                return consumed
            }
        }

        private mutating func matchEmphasis(_ run: NSRange, openers: inout EmphasisOpeners) {
            let marker = units[run.location]
            let before = scalar(at: run.location - 1)
            let after = scalar(at: NSMaxRange(run))
            if marker == 95, let before, let after,
               CharacterSet.alphanumerics.contains(before), CharacterSet.alphanumerics.contains(after) { return }

            let canOpen = NSMaxRange(run) < units.count && after?.properties.isWhitespace != true
            let canClose = run.location > 0 && before?.properties.isWhitespace != true
            var remaining = run
            if canClose {
                while remaining.length > 0,
                      let opener = openers.consume(marker: marker, length: remaining.length, canOpen: canOpen) {
                    let width = opener.length
                    let range = NSRange(opener.location..<(remaining.location + width))
                    if width >= 2 { Self.append(range, to: &bold) }
                    if !width.isMultiple(of: 2) { Self.append(range, to: &italic) }
                    remaining.location += width
                    remaining.length -= width
                }
            }
            if remaining.length > 0, canOpen { openers.push(remaining, marker: marker, canClose: canClose) }
        }

        // Closers arrive in end order. An outer span already supplies the same
        // trait to nested spans, so keep only it to make starts monotone too.
        private static func append(_ range: NSRange, to ranges: inout [NSRange]) {
            while let last = ranges.last, last.location >= range.location { ranges.removeLast() }
            ranges.append(range)
        }
    }

    /// Each syntax pass emits ordered ranges. Seek within each pass separately
    /// so a small edit or a layout chunk visits local matches in styling order,
    /// including multi-line spans that began before the changed paragraph.
    func forEachSpan(intersecting range: NSRange, _ visit: (Span, NSRange) -> Void) {
        for pass in passes {
            var low = pass.lowerBound, high = pass.upperBound
            while low < high {
                let middle = low + (high - low) / 2
                if NSMaxRange(spans[middle].range) <= range.location { low = middle + 1 }
                else { high = middle }
            }
            for index in low..<pass.upperBound {
                let span = spans[index]
                if span.range.location >= NSMaxRange(range) { break }
                let clipped = NSIntersectionRange(range, span.range)
                if clipped.length > 0 { visit(span, clipped) }
            }
        }
    }

    /// Include text edits and any syntax whose meaning changed beyond the edit
    /// (e.g. deleting a closing fence or a multi-line emphasis delimiter).
    func changedRange(from old: MarkdownStylePlan?) -> NSRange {
        guard let old else { return NSRange(location: 0, length: text.utf16.count) }
        let newUnits = Array(text.utf16)
        let oldUnits = Array(old.text.utf16)
        var prefix = 0
        while prefix < min(oldUnits.count, newUnits.count), oldUnits[prefix] == newUnits[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(oldUnits.count, newUnits.count) - prefix,
              oldUnits[oldUnits.count - 1 - suffix] == newUnits[newUnits.count - 1 - suffix] { suffix += 1 }
        let oldEnd = oldUnits.count - suffix
        let newEnd = newUnits.count - suffix
        let delta = newUnits.count - oldUnits.count
        var lower = prefix
        var upper = newEnd
        var unchanged: Set<Span> = []
        for span in old.spans {
            if NSMaxRange(span.range) <= prefix {
                unchanged.insert(span)
            } else if span.range.location >= oldEnd {
                unchanged.insert(Span(range: NSRange(location: span.range.location + delta, length: span.range.length), kind: span.kind))
            } else {
                lower = min(lower, span.range.location)
                upper = max(upper, min(newUnits.count, NSMaxRange(span.range) + delta))
            }
        }
        let current = Set(spans)
        for span in unchanged.symmetricDifference(current) {
            lower = min(lower, span.range.location)
            upper = max(upper, NSMaxRange(span.range))
        }
        // Include paragraph terminators so deleted heading/code attributes do
        // not survive in the insertion attributes on an otherwise empty line.
        let range = NSRange(location: min(lower, newUnits.count), length: max(0, min(upper, newUnits.count) - lower))
        return (text as NSString).paragraphRange(for: range)
    }
}

actor MarkdownStyleWorker {
    func prepare(_ text: String, previous: MarkdownStylePlan?) -> (MarkdownStylePlan, NSRange)? {
        guard !Task.isCancelled else { return nil }
        let plan = MarkdownStylePlan(text)
        guard !Task.isCancelled else { return nil }
        return (plan, plan.changedRange(from: previous))
    }
}

/// The line a text view's viewport is positioned on: the line fragment one
/// container inset below the viewport's top, where a jump or a mode switch
/// puts its target line, and how far that point sits below the fragment's top.
extension ViewportAnchor.EditorPosition {
    @MainActor init?(of textView: NSTextView) {
        guard let layoutManager = textView.layoutManager,
              let container = textView.textContainer,
              let storage = textView.textStorage, storage.length > 0 else { return nil }
        // One inset below the viewport's top in the text view is the
        // viewport's own top in container coordinates.
        let top = textView.visibleRect.minY
        let glyph = layoutManager.glyphIndex(for: NSPoint(x: 0, y: top), in: container)
        // Asking for the total glyph count forces TextKit to fill glyphs that
        // each styling chunk has just invalidated, even far from the viewport.
        guard layoutManager.isValidGlyphIndex(glyph) else { return nil }
        var line = NSRange()
        let fragment = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &line)
        self.init(characterIndex: layoutManager.characterIndexForGlyph(at: line.location),
                  verticalOffset: Double(top - fragment.minY))
    }

    /// The scroll offset that keeps the line in place after a reflow.
    @MainActor func scrollOffset(in textView: NSTextView) -> CGFloat? {
        guard let layoutManager = textView.layoutManager, let storage = textView.textStorage,
              characterIndex >= 0, characterIndex < storage.length, verticalOffset.isFinite else { return nil }
        let glyph = layoutManager.glyphIndexForCharacter(at: characterIndex)
        let fragment = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return max(0, fragment.minY + CGFloat(verticalOffset))
    }
}

@MainActor
final class MarkdownStylingController {
    private let worker = MarkdownStyleWorker()
    private var pending: Task<Void, Never>?
    private var previous: MarkdownStylePlan?
    private weak var previousTarget: NSTextView?
    private var previousSourceRevision: UInt64?
    private var previousTypography: TypographySettings?
    private var generation = 0

    func schedule(in textView: NSTextView, sourceRevision: (@MainActor () -> UInt64?)? = nil,
                  willApply: @escaping @MainActor () -> Void = {}, didApply: @escaping @MainActor () -> Void = {}) {
        generation &+= 1
        let revision = generation
        pending?.cancel()
        let text = textView.string
        let typography = (textView as? MarkdownSourceTextView)?.typography ?? TypographySettings()
        let previous = previousTarget === textView && previousTypography == typography ? previous : nil
        let initialSourceRevision = sourceRevision?()
        // The editor's attributed storage survives switching hosts. A fully
        // applied plan remains valid when the source and typography match.
        if previous != nil, let initialSourceRevision, previousSourceRevision == initialSourceRevision {
            pending = nil
            return
        }
        func sourceIsCurrent(in view: NSTextView) -> Bool {
            // The session's NSTextStorage delegate increments the revision on
            // character changes. Attribute edits do not invalidate the plan.
            if let sourceRevision, let initialSourceRevision {
                return sourceRevision() == initialSourceRevision
            }
            return (view.string as NSString).isEqual(to: text)
        }
        let worker = worker
        pending = Task { [weak self, weak textView] in
            // Coalesce rapid input and IME commits before doing syntax work.
            try? await Task.sleep(for: .milliseconds(25))
            guard !Task.isCancelled, let (plan, range) = await worker.prepare(text, previous: previous),
                  !Task.isCancelled, let self, self.generation == revision,
                  let textView, !textView.hasMarkedText(), sourceIsCurrent(in: textView) else { return }
            // Loads, large pastes and fence edits can invalidate the entire
            // document. Apply bounded chunks and yield between them so even
            // these updates do not monopolize the main actor.
            self.previous = nil
            var cursor = range.location
            let source = text as NSString
            repeat {
                guard !Task.isCancelled, self.generation == revision,
                      !textView.hasMarkedText(), sourceIsCurrent(in: textView) else { return }
                let chunk = source.rangeOfComposedCharacterSequences(for:
                    NSRange(location: cursor, length: min(8_192, NSMaxRange(range) - cursor)))
                willApply()
                let selection = textView.selectedRanges
                let scrollView = textView.enclosingScrollView
                let origin = scrollView.map { _ in textView.visibleRect.origin }
                let line = scrollView.flatMap { _ in ViewportAnchor.EditorPosition(of: textView) }
                MarkdownTextStyler.apply(plan, range: chunk, to: textView)
                // AppKit emits a selection notification even for an identical
                // assignment. Attribute-only styling must not invalidate a
                // structured command waiting for its native event boundary.
                if textView.selectedRanges != selection {
                    textView.selectedRanges = selection
                }
                if let scrollView, textView.enclosingScrollView === scrollView, var origin {
                    // The first asynchronous font reflow can grow a previously
                    // short text view with a negative frame origin. Keep the
                    // document top-aligned, otherwise the gutter/scroll probes
                    // look below the text.
                    textView.setFrameOrigin(.zero)
                    // Keep the viewport on the same line, not at the same
                    // offset: the first styling of a new text view changes
                    // every line's height, and the old offset would show other
                    // text than the line a mode switch or a jump put there.
                    // Lay out the restored viewport before AppKit clamps to
                    // the resized view. Measuring the anchor row alone can
                    // leave too little scrollable height below it.
                    let y = line?.scrollOffset(in: textView) ?? origin.y
                    if let targetY = editorClipTargetY(for: y, in: scrollView) {
                        origin.y = targetY
                    }
                    let clip = scrollView.contentView
                    clip.scroll(to: origin)
                    scrollView.reflectScrolledClipView(clip)
                }
                didApply()
                cursor = NSMaxRange(chunk)
                if cursor < NSMaxRange(range) { await Task.yield() }
            } while cursor < NSMaxRange(range)
            self.previous = plan
            self.previousTarget = textView
            self.previousSourceRevision = initialSourceRevision
            self.previousTypography = typography
        }
    }

    func flush() async {
        repeat {
            let revision = generation
            await pending?.value
            if revision == generation { return }
        } while true
    }
    deinit { pending?.cancel() }
}

enum MarkdownTextStyler {
    private static let headingSizes: [CGFloat] = [27, 24, 21, 18, 17, 16]

    @MainActor static func apply(to textView: NSTextView) {
        let plan = MarkdownStylePlan(textView.string)
        apply(plan, range: NSRange(location: 0, length: (plan.text as NSString).length), to: textView)
    }

    @MainActor static func apply(_ plan: MarkdownStylePlan, range: NSRange, to textView: NSTextView) {
        guard !textView.hasMarkedText() else { return }
        guard let storage = textView.textStorage, range.length > 0 else {
            synchronizeTypingAttributes(in: textView)
            return
        }
        let typography = (textView as? MarkdownSourceTextView)?.typography ?? TypographySettings()
        let size = typography.effectiveFontSize
        let scale = size / 16
        let font = typography.editorFont.font(size: size)
        let manager = NSFontManager.shared
        // Reuse conversions within this chunk. A single kind may have several
        // input fonts, for example italic over both regular and bold text.
        var fonts: [MarkdownStylePlan.Kind: [NSFont: NSFont]] = [:]
        func styledFont(_ kind: MarkdownStylePlan.Kind, from base: NSFont) -> NSFont {
            if let cached = fonts[kind]?[base] { return cached }
            let result: NSFont
            switch kind {
            case .heading1, .heading2, .heading3, .heading4, .heading5, .heading6:
                let size = headingSizes[kind.rawValue - 1] * scale
                result = manager.convert(typography.editorFont.font(size: size), toHaveTrait: .boldFontMask)
            case .inlineCode:
                let bold = manager.traits(of: base).contains(.boldFontMask)
                result = NSFont.monospacedSystemFont(ofSize: base.pointSize * 0.9375, weight: bold ? .bold : .regular)
            case .bold, .italic:
                result = manager.convert(base, toHaveTrait: kind == .bold ? .boldFontMask : .italicFontMask)
            default: return base
            }
            fonts[kind, default: [:]][base] = result
            return result
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4 * scale
        paragraph.paragraphSpacing = 7 * scale
        var autoClosings: [NSRange] = []
        storage.enumerateAttribute(.markdownAutoClosing, in: range) { value, span, _ in
            if value != nil { autoClosings.append(span) }
        }
        storage.beginEditing()
        storage.setAttributes([.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph], range: range)
        for span in autoClosings { storage.addAttribute(.markdownAutoClosing, value: true, range: span) }
        plan.forEachSpan(intersecting: range) { span, clipped in
            let attributes: [NSAttributedString.Key: Any]
            switch span.kind {
            case .code: attributes = [.markdownCodeBlock: true]
            case .codeText: attributes = [.font: NSFont.monospacedSystemFont(ofSize: 14 * scale, weight: .regular)]
            case .heading1, .heading2, .heading3, .heading4, .heading5, .heading6:
                attributes = [.font: styledFont(span.kind, from: font),
                              .foregroundColor: span.kind == .heading6 ? NSColor.secondaryLabelColor : NSColor.labelColor]
            case .quote: attributes = [.foregroundColor: NSColor.secondaryLabelColor]
            case .marker: attributes = [.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.monospacedSystemFont(ofSize: 15 * scale, weight: .regular)]
            case .inlineCode, .bold, .italic:
                storage.enumerateAttribute(.font, in: clipped, options: .longestEffectiveRangeNotRequired) { value, run, _ in
                    let styled = styledFont(span.kind, from: value as? NSFont ?? font)
                    if span.kind == .inlineCode {
                        storage.addAttributes([.font: styled, .backgroundColor: NSColor.textColor.withAlphaComponent(0.08)], range: run)
                    } else {
                        storage.addAttribute(.font, value: styled, range: run)
                    }
                }
                return
            case .strike: attributes = [.strikethroughStyle: NSUnderlineStyle.single.rawValue]
            case .link: attributes = [.foregroundColor: NSColor.linkColor]
            }
            storage.addAttributes(attributes, range: clipped)
        }
        storage.endEditing()
        synchronizeTypingAttributes(in: textView)
        textView.needsDisplay = true
    }

    /// Keeps AppKit's insertion attributes aligned with the styled source line.
    /// `isRichText == false` does not infer these attributes from syntax styling,
    /// so an input method otherwise renders its provisional Latin letters with
    /// NSTextView's 12pt default even when the caret is in a 24pt heading.
    @MainActor
    static func synchronizeTypingAttributes(in textView: NSTextView) {
        guard !textView.hasMarkedText(), let storage = textView.textStorage else { return }

        let typography = (textView as? MarkdownSourceTextView)?.typography ?? TypographySettings()
        let size = typography.effectiveFontSize
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = 4 * size / 16
        paragraphStyle.paragraphSpacing = 7 * size / 16
        var typingAttributes: [NSAttributedString.Key: Any] = [
            .font: typography.editorFont.font(size: size),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraphStyle
        ]

        if let index = insertionAttributeIndex(
            at: textView.selectedRange().location,
            in: storage.string as NSString
        ) {
            for key in [NSAttributedString.Key.font, .foregroundColor, .paragraphStyle] {
                if let value = storage.attribute(key, at: index, effectiveRange: nil) {
                    typingAttributes[key] = value
                }
            }
        }

        textView.typingAttributes = typingAttributes
    }

    /// Chooses the character whose visual style should be inherited at a caret.
    /// At a line terminator/end-of-document the preceding character owns the
    /// style; at a line start the following character does. Empty lines retain
    /// the base style carried by their newline.
    private static func insertionAttributeIndex(at location: Int, in string: NSString) -> Int? {
        guard string.length > 0 else { return nil }
        let clamped = max(0, min(location, string.length))
        func isNewline(at index: Int) -> Bool {
            guard let scalar = Unicode.Scalar(string.character(at: index)) else { return false }
            return CharacterSet.newlines.contains(scalar)
        }

        if clamped < string.length, !isNewline(at: clamped) {
            return clamped
        }
        if clamped > 0, !isNewline(at: clamped - 1) {
            return clamped - 1
        }
        return min(clamped, string.length - 1)
    }

}
