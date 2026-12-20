import Foundation

/// Pure source edits. All ranges use UTF-16, just like NSTextView; nil means
/// the caller should use the native text-editing behavior.
public enum MarkdownEditing {
    public enum ParagraphStyle: Sendable {
        case quote, orderedList, unorderedList, taskList
    }

    public enum Action: Equatable, Sendable {
        case newline, softNewline, indent, outdent, deleteBackward
        case paragraph(ParagraphStyle)
        case type(String)
        case bold, italic, link, heading(Int), codeBlock, table
        case inlineCode, strikethrough, mathBlock
        case tableEdit(MarkdownTableEditing.Action)
    }

    public struct Edit: Equatable, Sendable {
        public let range: NSRange
        public let replacement: String
        public let selection: NSRange
        public let autoClosingPosition: Int?
    }

    public static func edit(
        _ text: String, selection: NSRange, action: Action, clipboard: String? = nil,
        autoClosingPositions: Set<Int> = []
    ) -> Edit? {
        // Ordinary letters take the native path without walking a large source
        // string to translate its selection into Swift indices.
        if case .type(let input) = action,
           input.utf16.count != 1 || (pairs[input] == nil && !pairs.values.contains(input)) { return nil }
        let source = text as NSString
        guard selection.location != NSNotFound, selection.location >= 0, selection.length >= 0,
              selection.location <= source.length, selection.length <= source.length - selection.location else { return nil }
        for boundary in [selection.location, NSMaxRange(selection)] where boundary > 0 && boundary < source.length {
            guard !UTF16.isLeadSurrogate(source.character(at: boundary - 1)) ||
                    !UTF16.isTrailSurrogate(source.character(at: boundary)) else { return nil }
        }
        switch action {
        case .newline, .softNewline:
            return newline(source, selection, soft: action == .softNewline)
        case .indent, .outdent:
            if let result = MarkdownTableEditing.navigationResult(text, selection: selection, backwards: action == .outdent) {
                // A recognized table owns Tab even when growth is refused.
                // Return a no-op so callers cannot fall back to native typing.
                return (try? result.get()) ?? replacing(NSRange(location: selection.location, length: 0), with: "", selection: selection)
            }
            return indent(source, selection, outdent: action == .outdent)
        case .inlineCode: return inlineCode(source, selection)
        case .strikethrough: return strike(source, selection)
        case .mathBlock: return mathBlock(source, selection)
        case .tableEdit(let tableAction):
            return MarkdownTableEditing.edit(text, selection: selection, action: tableAction)
        case .bold: return wrap(source, selection, marker: "**")
        case .italic: return wrap(source, selection, marker: "*")
        case .link: return link(source, selection, clipboard: clipboard)
        case .heading(let level): return heading(source, selection, level: level)
        case .paragraph(let style): return paragraph(source, selection, style: style)
        case .codeBlock: return block(source, selection, table: false)
        case .table: return block(source, selection, table: true)
        case .type(let input): return pair(source, selection, input: input,
                                           autoClosingPositions: autoClosingPositions)
        case .deleteBackward:
            guard selection.length == 0, selection.location > 0, selection.location < source.length else { return nil }
            let left = source.substring(with: NSRange(location: selection.location - 1, length: 1))
            let right = source.substring(with: NSRange(location: selection.location, length: 1))
            guard pairs[left] == right, autoClosingPositions.contains(selection.location),
                  !isEscaped(source, at: selection.location - 1) else { return nil }
            return replacing(NSRange(location: selection.location - 1, length: 2), with: "")
        }
    }

    private static func replacing(_ range: NSRange, with replacement: String, selection: NSRange? = nil,
                                  autoClosingPosition: Int? = nil) -> Edit {
        Edit(range: range, replacement: replacement,
             selection: selection ?? NSRange(location: range.location + replacement.utf16.count, length: 0),
             autoClosingPosition: autoClosingPosition)
    }

    static func supportsTopLevelTable(_ source: NSString, at location: Int) -> Bool {
        // NSString's native line API additionally splits NEL/LS/PS, while the
        // renderer only splits LF/CRLF/CR. Keep this context-only view at the
        // same UTF-16 offsets without inventing Markdown lines at those units.
        let source = (source as String).replacingOccurrences(of: "\u{0085}", with: "\u{FFFD}")
            .replacingOccurrences(of: "\u{2028}", with: "\u{FFFD}")
            .replacingOccurrences(of: "\u{2029}", with: "\u{FFFD}") as NSString
        let current = line(source, at: location)
        let parent = enclosingList(source, current: current)
        return current.prefix.markers.isEmpty && parent == nil
            && codeContext(source, through: location, current: current, parent: parent) == nil
    }

    static func tableListContentColumn(_ body: String) -> Int? {
        let prefix = Prefix(body)
        guard let marker = prefix.list else { return nil }
        return prefix.indent + marker.continuation.count
    }

    static func tableListOpeningFence(_ body: String) -> MarkdownFence? {
        let prefix = Prefix(body)
        guard prefix.list != nil, prefix.quoteCount == 0 else { return nil }
        return MarkdownFence.opening(in: (body as NSString).substring(from: prefix.end))
    }

    private struct Line {
        let range: NSRange
        let body: String
        let ending: String
        var prefix: Prefix { Prefix(body) }
        var isBlank: Bool { body.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    private static func line(_ source: NSString, at location: Int) -> Line {
        var start = 0, end = 0, contentsEnd = 0
        source.getLineStart(&start, end: &end, contentsEnd: &contentsEnd,
                            for: NSRange(location: location, length: 0))
        return Line(range: NSRange(location: start, length: end - start),
                    body: source.substring(with: NSRange(location: start, length: contentsEnd - start)),
                    ending: source.substring(with: NSRange(location: contentsEnd, length: end - contentsEnd)))
    }

    private static func lineEnding(_ source: NSString, for current: Line) -> String {
        let ending = current.ending.isEmpty && current.range.location > 0
            ? line(source, at: current.range.location - 1).ending : current.ending
        return ending.isEmpty ? "\n" : ending
    }

    private struct Marker {
        let range: NSRange
        let quote: Bool
        let next: String
        let continuation: String
    }

    private struct Prefix {
        let source: NSString
        var markers: [Marker] = []
        var end = 0
        var quoteCount: Int { markers.filter(\.quote).count }
        var list: Marker? { markers.last(where: { !$0.quote }) }
        var containerQuotes: [Marker] {
            markers.filter { $0.quote && $0.range.location < (list?.range.location ?? source.length) }
        }
        var indentStart: Int { containerQuotes.last.map { NSMaxRange($0.range) } ?? 0 }
        var indent: Int {
            MarkdownIndentation.width(String(source.substring(from: indentStart).prefix { $0 == " " || $0 == "\t" }))
        }

        init(_ text: String) {
            source = text as NSString
            var offset = 0
            while offset < source.length {
                while offset < source.length, [32, 9].contains(source.character(at: offset)) { offset += 1 }
                guard offset < source.length else { break }
                let tail = source.substring(from: offset)
                if tail.hasPrefix(">") {
                    let count = tail.hasPrefix("> ") || tail.hasPrefix(">\t") ? 2 : 1
                    let raw = source.substring(with: NSRange(location: offset, length: count))
                    markers.append(Marker(range: NSRange(location: offset, length: count), quote: true,
                                          next: raw == ">" ? "> " : raw, continuation: raw))
                    offset += count
                } else if let match = tail.range(of: #"^(?:[-*+]|[0-9]{1,9}[.)])[ \t]+"#, options: .regularExpression) {
                    let raw = String(tail[match])
                    let delimiter = String(raw.prefix { $0 != " " && $0 != "\t" })
                    let gap = String(raw.dropFirst(delimiter.count))
                    var next = raw
                    if let number = Int(delimiter.dropLast()), let punctuation = delimiter.last {
                        next = "\(nextOrderedMarkerNumber(number))\(punctuation)\(gap)"
                    }
                    var count = raw.utf16.count
                    let rest = source.substring(from: offset + count)
                    if let task = rest.range(of: #"^\[[ xX]\](?:[ \t]+|$)"#, options: .regularExpression) {
                        count += rest[task].utf16.count
                        next += "[ ] "
                    }
                    let markerPrefix = source.substring(with: NSRange(location: indentStart, length: offset - indentStart))
                    let markerColumn = markerPrefix.unicodeScalars.reduce(0) { column, scalar in
                        column + (scalar == "\t" ? 4 - column % 4 : 1)
                    }
                    let width = MarkdownIndentation.contentColumn(markerIndent: markerColumn,
                        delimiterWidth: delimiter.count, gap: gap) - markerColumn
                    markers.append(Marker(range: NSRange(location: offset, length: count), quote: false,
                                          next: next, continuation: String(repeating: " ", count: width)))
                    offset += count
                } else { break }
            }
            end = offset
            // A thematic break is not an empty nested list.
            if MarkdownLine.isHorizontalRule(text) { markers = []; end = 0 }
        }

        func continued(soft: Bool) -> String {
            var result = "", previous = 0
            for (index, marker) in markers.enumerated() {
                result += source.substring(with: NSRange(location: previous, length: marker.range.location - previous))
                result += marker.quote || (!soft && index == markers.count - 1) ? marker.next : marker.continuation
                previous = NSMaxRange(marker.range)
            }
            result += source.substring(with: NSRange(location: previous, length: end - previous))
            return result
        }
    }

    private static func newline(_ source: NSString, _ selection: NSRange, soft: Bool) -> Edit {
        let current = line(source, at: selection.location)
        let prefix = current.prefix
        let beforeCaret = (current.body as NSString).substring(to: min(selection.location - current.range.location, current.body.utf16.count))
        let newline = lineEnding(source, for: current)
        let parent = enclosingList(source, current: current)
        if let code = codeContext(source, through: selection.location, current: current, parent: parent) {
            if code.isOpeningFence {
                return replacing(selection, with: newline + prefix.continued(soft: true))
            }
            // Quotes are containers, not code indentation. Retain them, but
            // never interpret a literal '- ' or '1. ' inside a fence as a list.
            let quoteEnd = prefix.markers.filter(\.quote).prefix(code.quotes).last.map { NSMaxRange($0.range) } ?? 0
            let head = (beforeCaret as NSString).substring(to: min(quoteEnd, beforeCaret.utf16.count))
            let rest = String(beforeCaret.dropFirst(head.count))
            return replacing(selection, with: newline + head + String(rest.prefix { $0 == " " || $0 == "\t" }))
        }
        guard selection.location - current.range.location >= prefix.end else {
            return replacing(selection, with: newline)
        }
        if !soft, selection.length == 0, let last = prefix.markers.last,
           (current.body as NSString).substring(from: prefix.end).trimmingCharacters(in: .whitespaces).isEmpty {
            // Exit one container at a time: '> - ' becomes '> ', then ''.
            return replacing(NSRange(location: current.range.location + last.range.location,
                                     length: current.body.utf16.count - last.range.location), with: "")
        }
        if !soft, prefix.list == nil, let parent {
            return replacing(selection, with: newline + parent.prefix.continued(soft: false))
        }
        let insertion = newline + prefix.continued(soft: soft)
        if !soft, selection.length == 0,
           let renumbered = renumberedNewline(source, current: current, selection: selection,
                                             prefix: prefix, insertion: insertion) {
            return renumbered
        }
        return replacing(selection, with: insertion)
    }

    private static func renumberedNewline(_ source: NSString, current: Line, selection: NSRange,
                                           prefix: Prefix, insertion: String) -> Edit? {
        guard let marker = prefix.list else { return nil }
        let expression = try! NSRegularExpression(pattern: #"^([0-9]{1,9})([.)])"#)
        guard let opening = expression.firstMatch(in: marker.next,
                                                   range: NSRange(location: 0, length: marker.next.utf16.count)),
              let numberRange = Range(opening.range(at: 1), in: marker.next),
              let number = Int(marker.next[numberRange]),
              let punctuationRange = Range(opening.range(at: 2), in: marker.next) else { return nil }
        let punctuation = String(marker.next[punctuationRange])
        var nextNumber = nextOrderedMarkerNumber(number)
        var position = NSMaxRange(current.range)
        var changes: [Change] = []
        while position < source.length {
            let candidate = line(source, at: position)
            guard NSMaxRange(candidate.range) > position else { break }
            position = NSMaxRange(candidate.range)
            if candidate.body.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            let other = candidate.prefix
            guard other.containerQuotes.count == prefix.containerQuotes.count else { break }
            if other.indent > prefix.indent { continue }
            guard other.indent == prefix.indent, let sibling = other.list else { break }
            let raw = (candidate.body as NSString).substring(with: sibling.range)
            guard let match = expression.firstMatch(in: raw,
                                                    range: NSRange(location: 0, length: raw.utf16.count)),
                  let delimiter = Range(match.range(at: 2), in: raw),
                  raw[delimiter] == punctuation else { break }
            let range = NSRange(location: candidate.range.location + sibling.range.location + match.range(at: 1).location,
                                length: match.range(at: 1).length)
            changes.append(Change(range: range, text: String(nextNumber)))
            nextNumber = nextOrderedMarkerNumber(nextNumber)
        }
        guard let last = changes.last else { return nil }
        let editRange = NSRange(location: selection.location,
                                length: NSMaxRange(last.range) - selection.location)
        let tail = NSMutableString(string: source.substring(with: editRange))
        for change in changes.reversed() {
            tail.replaceCharacters(in: NSRange(location: change.range.location - editRange.location,
                                               length: change.range.length), with: change.text)
        }
        return replacing(editRange, with: insertion + (tail as String),
                         selection: NSRange(location: selection.location + insertion.utf16.count, length: 0))
    }

    private static func nextOrderedMarkerNumber(_ number: Int) -> Int {
        // Repeating the largest valid marker keeps the item in the list. HTML
        // increments its displayed ordinal from the first marker independently.
        min(number + 1, 999_999_999)
    }

    /// A content-column continuation belongs to the nearest enclosing item.
    /// This also keeps Return after a Shift-Return in that item's list.
    private static func enclosingList(_ source: NSString, current: Line) -> Line? {
        let prefix = current.prefix
        var position = current.range.location
        while position > 0 {
            let candidate = line(source, at: position - 1)
            position = candidate.range.location
            if candidate.body.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            let other = candidate.prefix
            guard other.containerQuotes.count == prefix.containerQuotes.count else { break }
            if let marker = other.list, other.indent < prefix.indent,
               other.indent + marker.continuation.count <= prefix.indent { return candidate }
            if other.indent < prefix.indent || (other.indent == 0 && prefix.indent == 0) { break }
        }
        return nil
    }

    /// Tracks fences with their quote/list container. A list-looking line in a
    /// fence is literal text, and leaving the container ends an unclosed fence.
    private struct CodeContext {
        let quotes: Int
        var isOpeningFence = false
    }

    private static func codeContext(_ source: NSString, through location: Int, current: Line,
                                    parent: Line?, checkIndentation: Bool = true) -> CodeContext? {
        var fence: (marker: MarkdownFence, quotes: Int, indent: Int, line: Int)?
        var position = 0
        let limit = min(source.length, NSMaxRange(current.range))
        while position <= location {
            if fence == nil {
                let remaining = NSRange(location: position, length: max(0, limit - position))
                let backtick = source.range(of: "```", options: .literal, range: remaining).location
                let tilde = source.range(of: "~~~", options: .literal, range: remaining).location
                let candidate = [backtick, tilde].filter { $0 != NSNotFound }.min()
                guard let candidate else { break }
                var candidateStart = 0, candidateEnd = 0, candidateContentsEnd = 0
                source.getLineStart(&candidateStart, end: &candidateEnd, contentsEnd: &candidateContentsEnd,
                                    for: NSRange(location: candidate, length: 0))
                position = candidateStart
            }
            var start = 0, end = 0, contentsEnd = 0
            source.getLineStart(&start, end: &end, contentsEnd: &contentsEnd,
                                for: NSRange(location: position, length: 0))
            guard start == position else { break }
            let bodyRange = NSRange(location: start, length: contentsEnd - start)
            let scanned = Line(range: NSRange(location: start, length: end - start),
                               body: source.substring(with: bodyRange),
                               ending: "")
            let prefix = scanned.prefix
            let quoteEnd = prefix.markers.filter(\.quote).prefix(fence?.quotes ?? prefix.quoteCount).last.map { NSMaxRange($0.range) } ?? 0
            let unquoted = (scanned.body as NSString).substring(from: quoteEnd)
            if let active = fence {
                if prefix.quoteCount < active.quotes || (!unquoted.trimmingCharacters(in: .whitespaces).isEmpty &&
                    MarkdownIndentation.width(unquoted) < active.indent) {
                    fence = nil
                } else {
                    if active.marker.isClosed(by: unquoted) {
                        fence = nil
                    }
                    guard end > position else { break }
                    position = end
                    continue
                }
            }
            let content = (scanned.body as NSString).substring(from: prefix.end)
            if let marker = MarkdownFence.opening(in: content) {
                let required = prefix.list.flatMap { marker -> Int? in
                    guard marker.range.location >= quoteEnd else { return nil }
                    return MarkdownIndentation.width((scanned.body as NSString).substring(with:
                        NSRange(location: quoteEnd, length: max(0, marker.range.location - quoteEnd))))
                        + marker.continuation.count
                } ?? 0
                fence = (marker, prefix.quoteCount, required, scanned.range.location)
            }
            guard end > position else { break }
            position = end
        }
        if let fence {
            return CodeContext(quotes: fence.quotes, isOpeningFence: fence.line == current.range.location)
        }
        guard checkIndentation, current.prefix.indent >= 4 else { return nil }
        // Four-space code outside a list; within a list, use its content column.
        if let parent, let marker = parent.prefix.list {
            let column = parent.prefix.indent + marker.continuation.count
            return current.prefix.indent >= column + 4 ? CodeContext(quotes: current.prefix.quoteCount) : nil
        }
        return CodeContext(quotes: current.prefix.containerQuotes.count)
    }

    private struct Change {
        let range: NSRange
        let text: String
    }

    private static func changedLines(_ source: NSString, _ selection: NSRange, changes: [Change]) -> Edit? {
        guard let first = changes.first, let last = changes.last else { return nil }
        let range = NSRange(location: first.range.location, length: NSMaxRange(last.range) - first.range.location)
        // Assemble in source order. Inserting thousands of markers into a
        // mutable string backwards would repeatedly move the processed suffix.
        var replacement = ""
        var cursor = first.range.location
        for change in changes {
            replacement += source.substring(with: NSRange(location: cursor, length: change.range.location - cursor))
            replacement += change.text
            cursor = NSMaxRange(change.range)
        }
        func mapped(_ position: Int) -> Int {
            var delta = 0
            for change in changes {
                if position < change.range.location { break }
                if position < NSMaxRange(change.range) { return change.range.location + delta + change.text.utf16.count }
                delta += change.text.utf16.count - change.range.length
            }
            return position + delta
        }
        let start = mapped(selection.location), end = mapped(NSMaxRange(selection))
        return replacing(range, with: replacement, selection: NSRange(location: start, length: end - start))
    }

    private static func selectedLines(_ source: NSString, _ selection: NSRange) -> [Line] {
        var result = [line(source, at: selection.location)]
        guard selection.length > 0 else { return result }
        let last = NSMaxRange(selection) - 1
        while let previous = result.last, NSMaxRange(previous.range) <= last,
              NSMaxRange(previous.range) < source.length {
            result.append(line(source, at: NSMaxRange(previous.range)))
        }
        return result
    }

    private static func indent(_ source: NSString, _ selection: NSRange, outdent: Bool) -> Edit? {
        var selected = selectedLines(source, selection)
        guard let first = selected.first, let marker = first.prefix.list else { return nil }
        let parent = enclosingList(source, current: first)
        guard codeContext(source, through: first.range.location, current: first, parent: parent) == nil else { return nil }
        let prefix = first.prefix
        var previous: Line?
        var position = first.range.location
        while position > 0 {
            let candidate = line(source, at: position - 1)
            position = candidate.range.location
            if candidate.body.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            let other = candidate.prefix
            if other.containerQuotes.count != prefix.containerQuotes.count { break }
            if other.indent <= prefix.indent && (!outdent || other.indent < prefix.indent) {
                previous = candidate
                break
            }
            if other.indent < prefix.indent { break }
        }
        let target: Int
        if outdent {
            guard prefix.indent > 0 else {
                return replacing(NSRange(location: selection.location, length: 0), with: "", selection: selection)
            }
            if let previous, previous.prefix.list != nil {
                target = previous.prefix.indent
            } else {
                target = max(0, prefix.indent - 4)
            }
        } else if let previous, let parentMarker = previous.prefix.list, previous.prefix.indent == prefix.indent {
            target = prefix.indent + parentMarker.continuation.count
        } else {
            target = prefix.indent + max(2, marker.continuation.count)
        }
        let delta = target - prefix.indent
        // Move the selected item's descendants and continuation lines with it.
        if let last = selected.last {
            var next = NSMaxRange(last.range)
            while next < source.length {
                let candidate = line(source, at: next)
                guard candidate.prefix.containerQuotes.count == prefix.containerQuotes.count, candidate.prefix.indent > prefix.indent else { break }
                selected.append(candidate)
                next = NSMaxRange(candidate.range)
            }
        }
        let changes = selected.compactMap { current -> Change? in
            let p = current.prefix
            guard p.containerQuotes.count == prefix.containerQuotes.count else { return nil }
            let whitespace = (current.body as NSString).substring(from: p.indentStart).prefix { $0 == " " || $0 == "\t" }
            return Change(range: NSRange(location: current.range.location + p.indentStart, length: whitespace.utf16.count),
                          text: String(repeating: " ", count: max(0, p.indent + delta)))
        }
        return changedLines(source, selection, changes: changes)
    }

    private static func wrap(_ source: NSString, _ selection: NSRange, marker: String) -> Edit? {
        let selected = source.substring(with: selection), width = marker.utf16.count
        let start = selection.location, end = NSMaxRange(selection)
        guard let unit = marker.utf16.first, !selected.contains(where: \.isNewline),
              !isEscaped(source, at: start) else { return nil }

        // A pair of stars belongs to bold. Only an odd run also carries italic.
        func matches(_ count: Int) -> Bool {
            width == 1 ? !count.isMultiple(of: 2) : count >= width
        }
        func runBefore(_ offset: Int, downTo limit: Int) -> Int {
            var i = offset
            while i > limit, source.character(at: i - 1) == unit { i -= 1 }
            return offset - i
        }
        func runAfter(_ offset: Int, upTo limit: Int) -> Int {
            var i = offset
            while i < limit, source.character(at: i) == unit { i += 1 }
            return i - offset
        }

        let leftRun = runBefore(start, downTo: 0)
        let rightRun = runAfter(end, upTo: source.length)
        var span = selection, content = selection
        if selection.length >= width * 2,
           matches(runAfter(start, upTo: end)), matches(runBefore(end, downTo: start)) {
            content = NSRange(location: start + width, length: selection.length - 2 * width)
        } else if matches(leftRun), matches(rightRun) {
            span = NSRange(location: start - width, length: selection.length + 2 * width)
        } else if marker.hasPrefix("*"), leftRun > 0 || rightRun > 0 {
            // Only stack emphasis on a complete complementary pair (* + **).
            // A partial selection would fuse a new marker with just one end.
            guard leftRun == rightRun, leftRun + width == 3,
                  !isEscaped(source, at: start - leftRun) else { return nil }
        }
        guard !isEscaped(source, at: span.location), !isEscaped(source, at: NSMaxRange(content)) else { return nil }

        func hasText(at offset: Int) -> Bool {
            offset >= 0 && offset < source.length &&
                Unicode.Scalar(source.character(at: offset))?.properties.isWhitespace != true
        }
        let limit = NSMaxRange(content)
        // In **a**« and »**b** the left marker closes and the right one opens.
        // Check the existing markers both when stacking and when unwrapping.
        let surroundingWidth = span == content ? leftRun : width
        if surroundingWidth > 0, content.length > 0,
           !hasText(at: content.location), !hasText(at: limit - 1),
           hasText(at: content.location - surroundingWidth - 1), hasText(at: limit + surroundingWidth) { return nil }

        // An internal closer or opener would move the formatting onto the
        // prose between independent spans, with or without the outer markers selected.
        var cursor = content.location
        while cursor < limit {
            let remaining = NSRange(location: cursor, length: limit - cursor)
            let runStart = source.range(of: marker, options: .literal, range: remaining).location
            guard runStart != NSNotFound else { break }
            cursor = runStart + runAfter(runStart, upTo: limit)
            let escaped = isEscaped(source, at: runStart) ? 1 : 0
            guard matches(cursor - runStart - escaped) else { continue }
            let canClose = runStart > content.location && hasText(at: runStart - 1)
            let canOpen = cursor < limit && hasText(at: cursor)
            if canClose || canOpen { return nil }
        }
        if span != content {
            return replacing(span, with: source.substring(with: content),
                             selection: NSRange(location: span.location, length: content.length))
        }
        return replacing(selection, with: marker + selected + marker,
                         selection: NSRange(location: start + width, length: selection.length))
    }

    private static func strike(_ source: NSString, _ selection: NSRange) -> Edit? {
        let text = source.substring(with: selection)
        guard !text.contains(where: \.isNewline), !isEscaped(source, at: selection.location) else { return nil }
        let start = selection.location, end = NSMaxRange(selection)
        let adjacent = (start > 0 && source.character(at: start - 1) == 126)
            || (end < source.length && source.character(at: end) == 126)
        // An empty pair of markers (~~~~) opens a code fence at line start.
        // Select the spacer so typing the first character replaces it.
        if selection.length == 0 {
            guard !adjacent else { return nil }
            return replacing(selection, with: "~~ ~~", selection: NSRange(location: start + 2, length: 1))
        }
        if adjacent {
            guard start >= 2, end + 2 <= source.length,
                  !isEscaped(source, at: start - 2),
                  source.substring(with: NSRange(location: start - 2, length: 2)) == "~~",
                  source.substring(with: NSRange(location: end, length: 2)) == "~~",
                  (start == 2 || source.character(at: start - 3) != 126),
                  (end + 2 == source.length || source.character(at: end + 2) != 126) else { return nil }
        }
        // Only unwrap a single span. Stripping just the outermost markers of
        // two adjacent spans would cross out the intervening prose instead.
        if text.hasPrefix("~") || text.hasSuffix("~") || text.contains("~~") {
            guard !adjacent, text.hasPrefix("~~"), text.hasSuffix("~~"), text.utf16.count > 4,
                  !text.hasPrefix("~~~"), !text.hasSuffix("~~~"),
                  !text.dropFirst(2).dropLast(2).contains("~~") else { return nil }
        }
        return wrap(source, selection, marker: "~~")
    }

    /// Choose a code delimiter wider than any literal run in the selection.
    /// Mirror the renderer's removal of one padding space at each edge.
    private static func inlineCode(_ source: NSString, _ selection: NSRange) -> Edit? {
        let text = source.substring(with: selection)
        guard !text.contains(where: \.isNewline) else { return nil }
        var longest = 0, run = 0
        for unit in text.utf16 {
            run = unit == 96 ? run + 1 : 0
            longest = max(longest, run)
        }
        let pad = text.hasPrefix("`") || text.hasSuffix("`")
            || (text.hasPrefix(" ") && text.hasSuffix(" ") && text.contains { $0 != " " })
        let delimiter = String(repeating: "`", count: longest + 1)
        let left = delimiter + (pad ? " " : "")
        let right = (pad ? " " : "") + delimiter
        let width = left.utf16.count
        let start = selection.location - width, end = NSMaxRange(selection) + width
        if start >= 0, end <= source.length,
           source.substring(with: NSRange(location: start, length: width)) == left,
           source.substring(with: NSRange(location: NSMaxRange(selection), length: width)) == right,
           (start == 0 || source.character(at: start - 1) != 96),
           (end == source.length || source.character(at: end) != 96),
           !isEscaped(source, at: start) {
            return replacing(NSRange(location: start, length: end - start), with: text,
                             selection: NSRange(location: start, length: selection.length))
        }
        // Selecting the whole span is also a toggle. Two separate code
        // spans must never be mistaken for one pair of delimiters.
        let opening = text.prefix { $0 == "`" }.count
        if opening > 0, opening * 2 < selection.length,
           text.reversed().prefix(while: { $0 == "`" }).count == opening {
            var content = String(text.dropFirst(opening).dropLast(opening))
            let runs = content.utf16.split(whereSeparator: { $0 != 96 })
            if !runs.contains(where: { $0.count == opening }) {
                if content.hasPrefix(" "), content.hasSuffix(" "), content.contains(where: { $0 != " " }) {
                    content = String(content.dropFirst().dropLast())
                }
                return replacing(selection, with: content,
                                 selection: NSRange(location: selection.location, length: content.utf16.count))
            }
        }
        guard (selection.location == 0 || source.character(at: selection.location - 1) != 96),
              (NSMaxRange(selection) == source.length || source.character(at: NSMaxRange(selection)) != 96),
              !isEscaped(source, at: selection.location) else { return nil }
        return replacing(selection, with: left + text + right,
                         selection: NSRange(location: selection.location + width, length: selection.length))
    }

    private static func mathBlock(_ source: NSString, _ selection: NSRange) -> Edit? {
        let selected = source.substring(with: selection)
        guard !selected.contains("$$") else { return nil }
        let newline = lineEnding(source, for: line(source, at: selection.location))
        let start = selection.location, end = NSMaxRange(selection)
        if start >= 2, end + 2 <= source.length,
           source.substring(with: NSRange(location: start - 2, length: 2)) == "$$",
           source.substring(with: NSRange(location: end, length: 2)) == "$$",
           (start == 2 || [10, 13].contains(source.character(at: start - 3))),
           (end + 2 == source.length || [10, 13].contains(source.character(at: end + 2))) {
            return replacing(NSRange(location: start - 2, length: selection.length + 4), with: selected,
                             selection: NSRange(location: start - 2, length: selection.length))
        }
        let before = start > 0 && ![10, 13].contains(source.character(at: start - 1)) ? newline : ""
        let after = end < source.length && ![10, 13].contains(source.character(at: end)) ? newline : ""
        // Single-line formulas stay editable directly from Preview.
        let multiline = selected.contains(where: \.isNewline)
        let open = before + "$$" + (multiline ? newline : "")
        let close = (multiline && selected.last?.isNewline != true ? newline : "") + "$$"
        let trailing = selected.last?.isNewline == true ? newline : after
        return replacing(selection, with: open + selected + close + trailing,
                         selection: NSRange(location: start + open.utf16.count, length: selection.length))
    }

    private static func link(_ source: NSString, _ selection: NSRange, clipboard: String?) -> Edit {
        let selected = source.substring(with: selection)
        // Toggle either a whole selected link or just its selected label.
        let whole = selected as NSString
        if selected.hasPrefix("["), let split = selected.range(of: "]("), selected.hasSuffix(")") {
            let label = String(selected[selected.index(after: selected.startIndex)..<split.lowerBound])
            let suffix = whole.substring(from: NSRange(split, in: selected).location + 1)
            if destinationLength(suffix) == suffix.utf16.count {
                return replacing(selection, with: label, selection: NSRange(location: selection.location, length: label.utf16.count))
            }
        }
        if selection.location > 0, source.character(at: selection.location - 1) == 91,
           NSMaxRange(selection) < source.length, source.character(at: NSMaxRange(selection)) == 93,
           let count = destinationLength(source.substring(from: NSMaxRange(selection) + 1)) {
            return replacing(NSRange(location: selection.location - 1, length: selection.length + count + 2), with: selected,
                             selection: NSRange(location: selection.location - 1, length: selection.length))
        }
        let url = clipboardURL(clipboard)
        let replacement = "[\(selected)](\(url ?? ""))"
        let caret = selection.length == 0 ? selection.location + 1 : selection.location + selection.length + 3
        return replacing(selection, with: replacement,
                         selection: url != nil && selection.length > 0
                            ? NSRange(location: selection.location + 1, length: selection.length)
                            : NSRange(location: caret, length: 0))
    }

    private static func destinationLength(_ string: String) -> Int? {
        guard string.first == "(" else { return nil }
        var depth = 0, escaped = false, length = 0
        for char in string {
            length += char.utf16.count
            if escaped { escaped = false; continue }
            if char == "\\" { escaped = true; continue }
            if char == "(" { depth += 1 }
            if char == ")" { depth -= 1; if depth == 0 { return length } }
            if char.isNewline { return nil }
        }
        return nil
    }

    public static func clipboardURL(_ string: String?) -> String? {
        guard let value = string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, !value.contains(where: \.isWhitespace),
              let url = URLComponents(string: value), let scheme = url.scheme?.lowercased(),
              (["http", "https"].contains(scheme) && !(url.host ?? "").isEmpty) ||
                (scheme == "mailto" && url.path.contains("@")),
              let destination = url.url?.absoluteString else { return nil }
        // The clipboard supplies a URL, not authored Markdown. Preserve literal
        // entity spellings through the renderer's one HTML decode, and encode
        // URL characters that otherwise become Markdown destination syntax.
        return destination.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "(", with: "%28").replacingOccurrences(of: ")", with: "%29")
    }

    private static func heading(_ source: NSString, _ selection: NSRange, level: Int) -> Edit? {
        guard (0...6).contains(level),
              let items = editableParagraphLines(source, selectedLines(source, selection)) else { return nil }
        let marker = level == 0 ? "" : String(repeating: "#", count: level) + " "
        let changes = items.map { item -> Change in
            let tail = source.substring(with: item.content)
            let old = tail.range(of: #"^#{1,6}(?:[ \t]+|$)"#, options: .regularExpression).map { NSRange($0, in: tail).length } ?? 0
            return Change(range: NSRange(location: item.content.location, length: old), text: marker)
        }
        return changedLines(source, selection, changes: changes)
    }

    private static func block(_ source: NSString, _ selection: NSRange, table: Bool) -> Edit {
        let selected = source.substring(with: selection)
        let newline = lineEnding(source, for: line(source, at: selection.location))
        let leading = selection.location > 0 && ![10, 13].contains(source.character(at: selection.location - 1)) ? newline : ""
        let trailing = NSMaxRange(selection) < source.length && ![10, 13].contains(source.character(at: NSMaxRange(selection))) ? newline : ""
        if table {
            let header = selected.isEmpty ? "Column 1" : selected.components(separatedBy: .newlines).joined(separator: " ").replacingOccurrences(of: "|", with: "\\|")
            let body = "| \(header) | Column 2 |\(newline)| --- | --- |\(newline)|  |  |"
            return replacing(selection, with: leading + body + trailing,
                             selection: NSRange(location: selection.location + leading.utf16.count + 2, length: header.utf16.count))
        }
        let longestRun = selected.components(separatedBy: CharacterSet(charactersIn: "`").inverted).map(\.count).max() ?? 0
        let fence = String(repeating: "`", count: max(3, longestRun + 1))
        let body = fence + newline + selected + (selected.hasSuffix(newline) ? "" : newline) + fence
        return replacing(selection, with: leading + body + trailing,
                         selection: NSRange(location: selection.location + leading.utf16.count + fence.count + newline.utf16.count, length: selection.length))
    }

    private static let pairs = ["(": ")", "[": "]", "{": "}", "\"": "\"", "'": "'", "`": "`", "（": "）", "「": "」", "《": "》"]

    private static func isEscaped(_ source: NSString, at location: Int) -> Bool {
        var index = location, count = 0
        while index > 0, source.character(at: index - 1) == 92 { count += 1; index -= 1 }
        return count % 2 == 1
    }

    private static func pair(_ source: NSString, _ selection: NSRange, input: String,
                             autoClosingPositions: Set<Int>) -> Edit? {
        guard input.utf16.count == 1, pairs[input] != nil || pairs.values.contains(input),
              !isEscaped(source, at: selection.location) else { return nil }
        if selection.length == 0, selection.location < source.length, pairs.values.contains(input),
           autoClosingPositions.contains(selection.location),
           source.substring(with: NSRange(location: selection.location, length: 1)) == input {
            return replacing(selection, with: "", selection: NSRange(location: selection.location + 1, length: 0))
        }
        guard let closing = pairs[input] else { return nil }
        if selection.length == 0 {
            let before = source.substring(to: selection.location).last
            let after = source.substring(from: selection.location).first
            if after?.isLetter == true || after?.isNumber == true { return nil }
            if input == closing, before?.isLetter == true || before?.isNumber == true || before == "`" { return nil }
        }
        return replacing(selection, with: input + source.substring(with: selection) + closing,
                         selection: NSRange(location: selection.location + input.utf16.count, length: selection.length),
                         autoClosingPosition: selection.location + input.utf16.count + selection.length)
    }
}

private extension MarkdownEditing {
    /// One marker per source line. A quote wraps the whole line, while list
    /// commands work inside leading quotes and leave the rest of the body alone.
    private struct ParagraphLine {
        let start: Int
        let content: NSRange
        let quote: NSRange
        let quoteDepth: Int
        let indent: Int
        let indentation: NSRange
        let marker: NSRange
        let delimiter: String
        let checkbox: String?
        let contentColumn: Int

        init?(_ line: Line, prefix: Prefix) {
            let source = prefix.source
            start = line.range.location
            content = NSRange(location: start + prefix.end, length: source.length - prefix.end)
            let quotes = prefix.markers.prefix(while: \.quote)
            quoteDepth = quotes.count
            let leading = line.body.utf16.prefix { $0 == 32 || $0 == 9 }.count
            quote = NSRange(location: line.range.location + leading, length: quotes.first?.range.length ?? 0)
            let list = prefix.markers.dropFirst(quoteDepth).first
            let offset = list?.range.location ?? prefix.end
            let indentStart = quotes.last.map { NSMaxRange($0.range) } ?? 0
            indentation = NSRange(location: start + indentStart, length: offset - indentStart)
            indent = MarkdownIndentation.width(source.substring(with: NSRange(location: indentStart, length: offset - indentStart)))
            let raw = list.map { source.substring(with: $0.range) } ?? ""
            delimiter = String(raw.prefix { $0 != " " && $0 != "\t" })
            let gap = raw.dropFirst(delimiter.count).prefix { $0 == " " || $0 == "\t" }
            // Excess marker padding starts indented code, not a wider gap.
            guard MarkdownIndentation.width(String(gap), startingAt: indent + delimiter.count) <= 4 else { return nil }
            marker = NSRange(location: line.range.location + offset, length: delimiter.utf16.count + gap.utf16.count)
            contentColumn = indent + (list?.continuation.count ?? 2)
            // Recognize bare checkboxes as well. Converting "[X] done" into
            // a task must not prepend an unchecked box to the checked one.
            let body = source.substring(from: offset + marker.length)
            checkbox = body.range(of: #"^\[[ xX]\](?:[ \t]|$)"#, options: .regularExpression)
                .map { String(body[$0]) }
        }

        var ordered: Bool { delimiter.first?.isNumber == true }
        var bullet: Bool { !delimiter.isEmpty && !ordered }

        func matches(_ style: ParagraphStyle) -> Bool {
            switch style {
            case .quote: return quote.length > 0
            case .orderedList: return ordered
            case .unorderedList: return bullet
            case .taskList: return bullet && checkbox != nil
            }
        }
    }

    private static func editableParagraphLines(_ source: NSString, _ lines: [Line]) -> [ParagraphLine]? {
        guard let first = lines.first else { return nil }
        let parent = enclosingList(source, current: first)
        // A blank separator can have four columns of indent. Still check for
        // a fence at the actual selection start, even if we skip that line.
        func skip(_ line: Line) -> Bool { lines.count > 1 && line.isBlank }
        guard codeContext(source, through: first.range.location, current: first, parent: parent,
                          checkIndentation: !skip(first)) == nil else { return nil }
        var items: [ParagraphLine] = []
        // Track parent columns while walking the selection. Searching back
        // through previous siblings for every indented item is quadratic.
        var containers: [ParagraphLine] = []
        if let parent, let container = ParagraphLine(parent, prefix: parent.prefix) {
            containers.append(container)
        }
        for line in lines where !skip(line) {
            let prefix = line.prefix
            guard MarkdownFence.opening(in: prefix.source.substring(from: prefix.end)) == nil,
                  let item = ParagraphLine(line, prefix: prefix) else { return nil }
            while let last = containers.last,
                  last.quoteDepth != item.quoteDepth || item.indent < last.contentColumn {
                containers.removeLast()
            }
            if item.indent >= 4 {
                guard let container = containers.last, item.indent < container.contentColumn + 4 else { return nil }
            }
            if item.marker.length > 0 { containers.append(item) }
            items.append(item)
        }
        return items.isEmpty ? nil : items
    }

    static func paragraph(_ source: NSString, _ selection: NSRange, style: ParagraphStyle) -> Edit? {
        let lines = selectedLines(source, selection)
        guard let items = editableParagraphLines(source, lines) else { return nil }
        let remove = items.allSatisfy { $0.matches(style) }
        let quoteOffset = items.lazy.map { $0.quote.location - $0.start }.min() ?? 0
        var changes: [Change] = []
        // The renderer measures child indentation relative to the parent's
        // content column. Preserve that distance in both directions, including
        // a wide ordered marker shrinking to a bullet after a blank line.
        struct Level {
            let contentColumn: Int
            let newContentColumn: Int
            let number: Int
            let protectedFrom: Int?
        }
        var levels: [Level] = []
        var previousDepth: Int?
        for item in items {
            if previousDepth != item.quoteDepth { levels.removeAll() }
            previousDepth = item.quoteDepth
            var sibling: Level?
            while let last = levels.last, item.indent < last.contentColumn {
                sibling = levels.removeLast()
            }
            let number = sibling.map { nextOrderedMarkerNumber($0.number) }
                ?? (Int(item.delimiter.dropLast()) ?? 1)
            let shift = levels.last.map { $0.newContentColumn - $0.contentColumn } ?? 0
            let indent = item.indent + shift
            var newColumn = item.contentColumn + shift
            if shift != 0 {
                changes.append(Change(range: item.indentation, text: String(repeating: " ", count: indent)))
            }
            if style == .quote {
                if remove {
                    changes.append(Change(range: item.quote, text: ""))
                } else if !item.matches(style) {
                    // Preserve relative indentation *inside* the quotation.
                    changes.append(Change(range: NSRange(location: item.start + quoteOffset, length: 0), text: "> "))
                }
            } else if style == .taskList {
                if remove, let checkbox = item.checkbox {
                    changes.append(Change(range: NSRange(location: NSMaxRange(item.marker), length: checkbox.utf16.count), text: ""))
                } else if !item.matches(style) {
                    let bullet = item.bullet ? item.delimiter : "-"
                    changes.append(Change(range: item.marker, text: bullet + (item.checkbox == nil ? " [ ] " : " ")))
                    newColumn = indent + 2
                }
            } else if remove {
                // A checked item retains its authored status even without a bullet.
                changes.append(Change(range: item.marker, text: ""))
                newColumn = indent
            } else {
                let delimiter = style == .orderedList ? "\(number)." : (item.bullet ? item.delimiter : "-")
                changes.append(Change(range: item.marker, text: delimiter + " "))
                newColumn = indent + delimiter.count + 1
            }
            let affectsChildren = item.marker.length > 0 &&
                (item.contentColumn != newColumn || (style == .quote && (remove || !item.matches(style))))
            let threshold = newColumn > indent ? min(item.contentColumn, newColumn) : item.contentColumn
            levels.append(Level(contentColumn: item.contentColumn, newContentColumn: newColumn,
                                number: number, protectedFrom: affectsChildren ? threshold : nil))
        }

        // Do not move text outside the selected lines or silently detach an
        // unselected child/continuation. Selecting the entire group is safe.
        if let threshold = levels.compactMap(\.protectedFrom).min(),
           let depth = previousDepth, let last = lines.last {
            var position = NSMaxRange(last.range)
            while position < source.length {
                let next = line(source, at: position)
                position = NSMaxRange(next.range)
                let prefix = next.prefix
                let quotes = prefix.markers.prefix(while: \.quote).prefix(depth)
                guard quotes.count == depth else { break }
                let start = quotes.last.map { NSMaxRange($0.range) } ?? 0
                let body = prefix.source.substring(from: start)
                if body.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                if MarkdownIndentation.width(body) >= threshold { return nil }
                break
            }
        }
        return changedLines(source, selection, changes: changes)
    }
}

/// Shared with the renderer: structural tabs advance to four-column tab stops.
/// Marker gaps of five or more columns start code rather than widening the item.
enum MarkdownIndentation {
    /// Leading whitespace only, measured from its actual starting column.
    static func width(_ string: String, startingAt start: Int = 0) -> Int {
        var column = start
        for scalar in string.unicodeScalars {
            if scalar == " " { column += 1 }
            else if scalar == "\t" { column += 4 - column % 4 }
            else { break }
        }
        return column - start
    }

    static func contentColumn(markerIndent: Int, delimiterWidth: Int, gap: String) -> Int {
        let start = markerIndent + delimiterWidth
        let width = width(gap, startingAt: start)
        return start + (width >= 5 ? 1 : max(width, 1))
    }

    /// Remove only structural columns. If the boundary cuts a tab, keep its
    /// unused columns as spaces; characters after the boundary remain literal.
    static func dropping(_ string: String, columns: Int) -> String {
        var column = 0
        var rest = string.unicodeScalars[...]
        while column < columns, let scalar = rest.first {
            let next: Int
            if scalar == " " { next = column + 1 }
            else if scalar == "\t" { next = column + 4 - column % 4 }
            else { break }
            rest = rest.dropFirst()
            if next > columns {
                return String(repeating: " ", count: next - columns) + String(rest)
            }
            column = next
        }
        return String(rest)
    }
}
