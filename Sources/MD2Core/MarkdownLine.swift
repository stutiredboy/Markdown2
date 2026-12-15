import Foundation

enum MarkdownLine {
    static func heading(in line: String) -> (level: Int, title: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let level = trimmed.unicodeScalars.prefix { $0 == "#" }.count

        guard (1...6).contains(level) else { return nil }
        let afterHashes = trimmed.droppingScalars(level)
        guard afterHashes.hasScalarPrefix(" ") else { return nil }

        let rawTitle = afterHashes
            .droppingScalars(1)
            .trimmingCharacters(in: .whitespaces)

        guard !rawTitle.isEmpty else { return nil }

        let cleanedTitle = rawTitle.replacingOccurrences(
            of: #"\s+#+\s*$"#,
            with: "",
            options: .regularExpression
        )

        return (level, cleanedTitle)
    }

    static func fenceMarker(in line: String) -> String? {
        MarkdownFence.opening(in: line)?.marker
    }

    /// A pipe inside an ATX heading is title text, never a table column.
    static func isPipeTableLine(_ line: String) -> Bool {
        guard line.contains("|") else { return false }
        let first = line.unicodeScalars.first { !CharacterSet.whitespaces.contains($0) }
        return first != "#" || heading(in: line) == nil
    }

    static func setextHeadingLevel(in line: String) -> Int? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)

        guard trimmed.count >= 1 else { return nil }

        if Set(trimmed) == Set<Character>(["="]) {
            return 1
        }

        if trimmed.count >= 3, Set(trimmed) == Set<Character>(["-"]) {
            return 2
        }

        return nil
    }

    static func isIndentedCode(_ line: String) -> Bool {
        MarkdownIndentation.width(line) >= 4
    }

    static func stripCodeIndent(_ line: String) -> String {
        MarkdownIndentation.dropping(line, columns: 4)
    }

    /// Whether a trimmed line opens or continues a blockquote.
    static func isBlockquote(_ trimmed: String) -> Bool {
        trimmed.hasScalarPrefix(">")
    }

    /// A trimmed blockquote line's content: the text after `>` and one optional
    /// space or tab.
    static func blockquoteContent(_ trimmed: String) -> String {
        var content = trimmed.unicodeScalars.dropFirst()
        if content.first == " " || content.first == "\t" { content = content.dropFirst() }
        return String(content)
    }

    static func isHorizontalRule(_ line: String) -> Bool {
        var marker: Character?
        var count = 0
        // Preserve the trimmed Character boundaries and stop at the first
        // disqualifying character, without copying the rest of a prose line.
        for character in line.trimmingCharacters(in: .whitespaces) where !character.isWhitespace {
            if let marker {
                guard character == marker else { return false }
            } else {
                guard character == "-" || character == "*" || character == "_" else { return false }
                marker = character
            }
            count += 1
        }
        return count >= 3
    }
}
