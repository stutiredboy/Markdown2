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
    private let units: [UInt16]

    private static let marker = try! NSRegularExpression(pattern: #"^\s*(?:[-*+][ \t]+(?:\[[ xX]\](?:[ \t]+|$))?|[0-9]{1,9}[.)][ \t]+)"#)
    private static let patterns: [(NSRegularExpression, Kind)] = [
        (try! NSRegularExpression(pattern: #"\*\*[^*]+\*\*|__[^_]+__"#), .bold),
        // Start with the literal so ICU only checks the left boundary at an asterisk.
        (try! NSRegularExpression(pattern: #"\*(?<!\*\*)(?!\s)[^*]+(?<!\s)\*(?!\*)"#), .italic),
        (try! NSRegularExpression(pattern: MarkdownLinkSyntax.inlineLinkPattern(input: .rawSource)), .link)
    ]

    init(_ text: String) {
        self.text = text
        let units = Array(text.utf16)
        self.units = units
        var spans: [Span] = []
        var activeFence: MarkdownFence?
        // TextKit consumes UTF-16. Walk those offsets directly, without
        // converting Swift indices or compiling regexes for each source line.
        let source = text as NSString
        let length = units.count
        var start = 0
        while start < length {
            var end = start
            while end < length, units[end] != 10, units[end] != 13,
                  units[end] >= 32, units[end] != 0x85, units[end] != 0x2028, units[end] != 0x2029 {
                end += 1
            }
            var contentsEnd = end
            if end < length {
                if units[end] == 13 || units[end] == 10 {
                    let crlf = units[end] == 13 && end + 1 < length && units[end + 1] == 10
                    end += crlf ? 2 : 1
                } else {
                    // Keep Foundation's line boundaries for controls and
                    // Unicode line separators outside the ordinary LF/CR path.
                    source.getLineStart(nil, end: &end, contentsEnd: &contentsEnd,
                                        for: NSRange(location: start, length: 0))
                }
            }
            defer { start = end }
            let range = NSRange(location: start, length: contentsEnd - start)
            if activeFence == nil && range.length == 0 { continue }
            var firstOffset = start
            var ordinaryIndent = true
            while firstOffset < contentsEnd {
                let unit = units[firstOffset]
                if unit < 128, unit != 32, unit != 9 { break }
                guard let scalar = UnicodeScalar(unit), CharacterSet.whitespaces.contains(scalar) else { break }
                ordinaryIndent = ordinaryIndent && (scalar == " " || scalar == "\t")
                firstOffset += 1
            }
            let first = firstOffset < contentsEnd ? units[firstOffset] : nil
            if activeFence != nil || first == 96 || first == 126 {
                let line = source.substring(with: range)
                let opening = activeFence == nil ? MarkdownFence.opening(in: line) : nil
                if activeFence != nil || opening != nil {
                    if let fence = activeFence {
                        if first.map(UInt32.init) == fence.marker.unicodeScalars.first?.value,
                           fence.isClosed(by: line) { activeFence = nil }
                    } else {
                        activeFence = opening
                    }
                    // Shorter first keeps both starts and ends monotone.
                    spans.append(Span(range: range, kind: .codeText))
                    spans.append(Span(range: NSRange(location: start, length: end - start), kind: .code))
                    continue
                }
            }
            if first == 35 {
                let line = source.substring(with: range)
                let leading = line.drop { $0 == " " || $0 == "\t" }
                let level = leading.prefix { $0 == "#" }.count
                if (1...6).contains(level), leading.dropFirst(level).first == " " {
                    spans.append(Span(range: range, kind: Kind(rawValue: level)!))
                }
            } else if first == 62 {
                spans.append(Span(range: range, kind: .quote))
            } else if let first, first == 45 || first == 42 || first == 43 || (48...57).contains(first) {
                let marker = ordinaryIndent
                    ? Self.listMarker(in: units, start: start, first: firstOffset, end: contentsEnd)
                    : Self.marker.firstMatch(in: text, options: .anchored, range: range)?.range
                if let marker { spans.append(Span(range: marker, kind: .marker)) }
            }
        }
        let codeRanges = spans.filter { $0.kind == .code }.map(\.range)
        var passes = [spans.indices]
        let syntax = MarkdownRenderer.inlineSyntaxRanges(text)
        let inlineStart = spans.count
        spans.append(contentsOf: syntax.inlineCode.map { Span(range: $0, kind: .inlineCode) })
        passes.append(inlineStart..<spans.count)
        for (regex, kind) in Self.patterns {
            let first = spans.count
            let full = NSRange(location: 0, length: length)
            let matches: [NSTextCheckingResult]
            if kind == .link {
                // Both candidate scanning and the regex require adjacent ](.
                if source.range(of: "](", options: .literal).location != NSNotFound {
                    matches = MarkdownLinkSyntax.candidateRanges(in: text).compactMap {
                        regex.firstMatch(in: text, options: .anchored, range: $0)
                    }
                } else {
                    matches = []
                }
            } else {
                matches = regex.matches(in: text, range: full)
            }
            var codeIndex = 0
            for match in matches {
                while codeIndex < codeRanges.count, NSMaxRange(codeRanges[codeIndex]) <= match.range.location { codeIndex += 1 }
                if codeIndex < codeRanges.count, NSIntersectionRange(codeRanges[codeIndex], match.range).length > 0 { continue }
                spans.append(Span(range: match.range, kind: kind))
            }
            passes.append(first..<spans.count)
        }
        let strikeStart = spans.count
        for range in syntax.strike {
            if spans.count > strikeStart, let previous = spans.last,
               NSIntersectionRange(previous.range, range).length > 0 {
                spans[spans.count - 1] = Span(range: NSUnionRange(previous.range, range), kind: .strike)
            } else {
                spans.append(Span(range: range, kind: .strike))
            }
        }
        passes.append(strikeStart..<spans.count)
        self.spans = spans
        self.passes = passes
    }

    private static func listMarker(in text: [UInt16], start: Int, first: Int, end: Int) -> NSRange? {
        func afterSpace(from offset: Int) -> Int {
            var cursor = offset
            while cursor < end {
                let unit = text[cursor]
                if unit != 32 && unit != 9 { break }
                cursor += 1
            }
            return cursor
        }

        let ordered = (48...57).contains(text[first])
        var delimiter = first
        if ordered {
            while delimiter < end, delimiter - first < 10, (48...57).contains(text[delimiter]) { delimiter += 1 }
            guard delimiter < end, delimiter - first <= 9,
                  text[delimiter] == 46 || text[delimiter] == 41 else { return nil }
        }
        var finish = afterSpace(from: delimiter + 1)
        guard finish > delimiter + 1 else { return nil }
        if !ordered, finish + 2 < end, text[finish] == 91, text[finish + 2] == 93 {
            let check = text[finish + 1]
            if check == 32 || check == 120 || check == 88 {
                let trailing = afterSpace(from: finish + 3)
                if finish + 3 == end || trailing > finish + 3 { finish = trailing }
            }
        }
        return NSRange(location: start, length: finish - start)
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
    func changedRange(from old: MarkdownStylePlan?, actualEdit: NSRange? = nil) -> NSRange {
        guard let old else { return NSRange(location: 0, length: text.utf16.count) }
        let newUnits = units
        let oldUnits = old.units
        let prefixLimit = min(oldUnits.count, actualEdit?.location ?? newUnits.count)
        var prefix = 0
        while prefix < prefixLimit, oldUnits[prefix] == newUnits[prefix] { prefix += 1 }
        let suffixLimit = min(oldUnits.count - prefix, newUnits.count - (actualEdit.map(NSMaxRange) ?? prefix))
        var suffix = 0
        while suffix < suffixLimit,
              oldUnits[oldUnits.count - 1 - suffix] == newUnits[newUnits.count - 1 - suffix] { suffix += 1 }
        let oldEnd = oldUnits.count - suffix
        let newEnd = newUnits.count - suffix
        let delta = newUnits.count - oldUnits.count
        var lower = prefix
        var upper = newEnd
        func include(_ range: NSRange) {
            lower = min(lower, range.location)
            upper = max(upper, NSMaxRange(range))
        }

        func translated(_ range: NSRange) -> (range: NSRange, comparable: Bool) {
            if NSMaxRange(range) <= prefix { return (range, true) }
            if range.location >= oldEnd {
                return (NSRange(location: range.location + delta, length: range.length), true)
            }
            return (NSRange(location: range.location, length: max(0, NSMaxRange(range) + delta - range.location)), false)
        }

        // Every pass emits spans in source order. Compare each pass after
        // shifting its unchanged suffix and account for spans crossing the edit.
        for (oldPass, newPass) in zip(old.passes, passes) {
            var prior = oldPass.lowerBound
            var current = newPass.lowerBound
            while prior < oldPass.upperBound && current < newPass.upperBound {
                let oldSpan = old.spans[prior]
                let newSpan = spans[current]
                let (shifted, comparable) = translated(oldSpan.range)
                if !comparable {
                    include(shifted)
                    prior += 1
                    continue
                }
                if shifted.location <= newSpan.range.location {
                    if shifted != newSpan.range || oldSpan.kind != newSpan.kind { include(shifted) }
                    prior += 1
                }
                if newSpan.range.location <= shifted.location {
                    if shifted != newSpan.range || oldSpan.kind != newSpan.kind { include(newSpan.range) }
                    current += 1
                }
            }
            for index in prior..<oldPass.upperBound {
                include(translated(old.spans[index].range).range)
            }
            for index in current..<newPass.upperBound { include(spans[index].range) }
        }
        // Include paragraph terminators so deleted heading/code attributes do
        // not survive in the insertion attributes on an otherwise empty line.
        if let actualEdit, actualEdit.length == 0, lower == actualEdit.location, lower > 0 {
            lower -= 1
        }
        let range = NSRange(location: min(lower, newUnits.count), length: max(0, min(upper, newUnits.count) - lower))
        let source = text as NSString
        return source.rangeOfComposedCharacterSequences(for: source.paragraphRange(for: range))
    }
}

actor MarkdownStyleWorker {
    func prepare(_ text: String, previous: MarkdownStylePlan?, actualEdit: NSRange? = nil) -> (MarkdownStylePlan, NSRange)? {
        guard !Task.isCancelled else { return nil }
        let plan = MarkdownStylePlan(text)
        guard !Task.isCancelled else { return nil }
        return (plan, plan.changedRange(from: previous, actualEdit: actualEdit))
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
    private weak var previousStorage: NSTextStorage?
    private var previousSourceRevision: UInt64?
    private var previousTypography: TypographySettings?
    private var generation = 0
    private weak var editedStorage: NSTextStorage?
    private var editedRevision: UInt64?
    private var editedLength = 0
    // A recorded revision with no range has lost the continuous edit trail.
    private var dirtyRange: NSRange?

    func recordCharacterEdit(in storage: NSTextStorage, revision: UInt64, range: NSRange, delta: Int) {
        let continuing = editedStorage === storage && editedRevision != nil
        let priorRevision = continuing ? editedRevision : (previousStorage === storage ? previousSourceRevision : nil)
        let priorRange = continuing ? dirtyRange : nil
        let priorLength = continuing ? editedLength : previous?.text.utf16.count
        editedStorage = storage
        editedRevision = revision
        editedLength = storage.length
        dirtyRange = nil
        let (oldLength, lengthOverflow) = editedLength.subtractingReportingOverflow(delta)
        let (removedLength, removalOverflow) = range.length.subtractingReportingOverflow(delta)
        guard let priorRevision, priorRevision &+ 1 == revision, !continuing || priorRange != nil,
              !lengthOverflow, !removalOverflow, oldLength >= 0, removedLength >= 0, priorLength == oldLength,
              range.location >= 0, range.location <= min(oldLength, editedLength), range.length >= 0,
              range.length <= editedLength - range.location, removedLength <= oldLength - range.location else { return }
        guard let priorRange else {
            dirtyRange = range
            return
        }
        let lower = min(priorRange.location, range.location)
        let upper = max(NSMaxRange(range), NSMaxRange(priorRange) + delta)
        dirtyRange = NSRange(location: lower, length: upper - lower)
    }

    func schedule(in textView: NSTextView, sourceRevision: (@MainActor () -> UInt64?)? = nil,
                  willApply: @escaping @MainActor () -> Void = {}, didApply: @escaping @MainActor () -> Void = {}) {
        generation &+= 1
        let revision = generation
        pending?.cancel()
        let text = textView.string
        let typography = (textView as? MarkdownSourceTextView)?.typography ?? TypographySettings()
        guard let storage = textView.textStorage else {
            pending = nil
            return
        }
        let recordedEdit = editedStorage === storage && editedLength == storage.length ? dirtyRange : nil
        let initialSourceRevision = sourceRevision?()
        let matchingTarget = previousTarget === textView && previousStorage === storage && previousTypography == typography
        let sameRevision = initialSourceRevision != nil && initialSourceRevision == previousSourceRevision
        let reliableEdits = recordedEdit != nil && initialSourceRevision != nil && initialSourceRevision == editedRevision
        let previous = matchingTarget && (sameRevision || reliableEdits) ? previous : nil
        // The editor's attributed storage survives switching hosts. A fully
        // applied plan remains valid when the source and typography match.
        if previous != nil, sameRevision, editedRevision == nil {
            pending = nil
            return
        }
        func sourceIsCurrent(in view: NSTextView) -> Bool {
            guard view.textStorage === storage else { return false }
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
            guard !Task.isCancelled,
                  let (plan, range) = await worker.prepare(text, previous: previous,
                                                          actualEdit: reliableEdits ? recordedEdit : nil),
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
            guard !Task.isCancelled, self.generation == revision,
                  !textView.hasMarkedText(), sourceIsCurrent(in: textView) else { return }
            self.previous = plan
            self.previousTarget = textView
            self.previousStorage = storage
            self.previousSourceRevision = initialSourceRevision
            self.previousTypography = typography
            if self.editedStorage === storage, self.editedRevision == initialSourceRevision {
                self.editedRevision = nil
                self.dirtyRange = nil
            }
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
    @MainActor static func apply(to textView: NSTextView) {
        let plan = MarkdownStylePlan(textView.string)
        apply(plan, range: NSRange(location: 0, length: (plan.text as NSString).length), to: textView)
    }

    @MainActor static func apply(_ plan: MarkdownStylePlan, range: NSRange, to textView: NSTextView) {
        guard let storage = textView.textStorage, range.length > 0 else {
            synchronizeTypingAttributes(in: textView)
            return
        }
        let typography = (textView as? MarkdownSourceTextView)?.typography ?? TypographySettings()
        let size = typography.effectiveFontSize
        let scale = size / 16
        let font = typography.editorFont.font(size: size)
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
        var attributesByKind: [MarkdownStylePlan.Kind: [NSAttributedString.Key: Any]] = [:]
        func attributes(for kind: MarkdownStylePlan.Kind) -> [NSAttributedString.Key: Any] {
            if let existing = attributesByKind[kind] { return existing }
            let value: [NSAttributedString.Key: Any]
            switch kind {
            case .code: value = [.markdownCodeBlock: true]
            case .codeText: value = [.font: NSFont.monospacedSystemFont(ofSize: 14 * scale, weight: .regular)]
            case .heading1, .heading2, .heading3, .heading4, .heading5, .heading6:
                value = [.font: NSFontManager.shared.convert(typography.editorFont.font(size: max(17, 30 - CGFloat(kind.rawValue * 3)) * scale), toHaveTrait: .boldFontMask), .foregroundColor: NSColor.labelColor]
            case .quote: value = [.foregroundColor: NSColor.secondaryLabelColor]
            case .marker: value = [.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.monospacedSystemFont(ofSize: 15 * scale, weight: .regular)]
            case .inlineCode: value = [.font: NSFont.monospacedSystemFont(ofSize: 15 * scale, weight: .regular), .backgroundColor: NSColor.textColor.withAlphaComponent(0.08)]
            case .bold: value = [.font: NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)]
            case .italic: value = [.font: NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)]
            case .strike: value = [.strikethroughStyle: NSUnderlineStyle.single.rawValue]
            case .link: value = [.foregroundColor: NSColor.linkColor]
            }
            attributesByKind[kind] = value
            return value
        }
        plan.forEachSpan(intersecting: range) { span, clipped in
            storage.addAttributes(attributes(for: span.kind), range: clipped)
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
        let newline = unichar(10)

        if clamped < string.length, string.character(at: clamped) != newline {
            return clamped
        }
        if clamped > 0, string.character(at: clamped - 1) != newline {
            return clamped - 1
        }
        return min(clamped, string.length - 1)
    }

}
