import Foundation

/// Source positions for the same LF, CRLF and CR boundaries the renderer uses.
struct MarkdownSourceLine {
    let offset: Int
    let body: String
    let ending: String
    var end: Int { offset + body.utf16.count + ending.utf16.count }

    static func scan(_ text: String) -> [Self] {
        let bytes = text.utf8
        var start = bytes.startIndex
        var position = start
        var offset = 0
        var lines: [Self] = []
        while position < bytes.endIndex {
            let byte = bytes[position]
            guard byte == 10 || byte == 13 else {
                bytes.formIndex(after: &position)
                continue
            }
            let body = String(text[start..<position])
            bytes.formIndex(after: &position)
            let ending: String
            if byte == 13, position < bytes.endIndex, bytes[position] == 10 {
                bytes.formIndex(after: &position)
                ending = "\r\n"
            } else {
                ending = byte == 13 ? "\r" : "\n"
            }
            lines.append(Self(offset: offset, body: body, ending: ending))
            offset += body.utf16.count + ending.utf16.count
            start = position
        }
        lines.append(Self(offset: offset, body: String(text[start...]), ending: ""))
        return lines
    }

    static func index(of offset: Int, in lines: [Self]) -> Int {
        var lower = 0
        var upper = lines.count
        while lower + 1 < upper {
            let middle = lower + (upper - lower) / 2
            if lines[middle].offset <= offset { lower = middle }
            else { upper = middle }
        }
        return lower
    }
}

struct MarkdownSourceStructure {
    enum Kind: Equatable {
        case blank, paragraph, heading, rule, item, literal, formula, table, opaque
    }

    enum ContainerKind: Equatable {
        case item(contentColumn: Int)
        case quote
    }

    struct Container {
        let kind: ContainerKind
        let line: Int
        let parent: Int?
    }

    struct Row {
        let kind: Kind
        let parent: Int?
        let blockStart: Int
        let bodyOffset: Int
    }

    struct Fragment {
        let line: Int
        let offset: Int
        let body: String

        /// Dedenting may turn the remainder of a tab into synthetic spaces.
        /// Those spaces have no source positions; the authored suffix does.
        func replacingPrefix(with newBody: String) -> Self {
            let match = (body as NSString).range(of: newBody, options: [.backwards, .literal])
            let removed = match.location == NSNotFound ? body.utf16.count - newBody.utf16.count : match.location
            return Self(line: line, offset: offset + removed, body: newBody)
        }
    }

    var rows: [Row]
    var containers: [Container] = []
    var inlineUnits: [[Fragment]] = []
    var complete = true

    init(count: Int) {
        rows = Array(repeating: Row(kind: .blank, parent: nil, blockStart: 0, bodyOffset: 0), count: count)
    }

    mutating func append(_ kind: ContainerKind, row: Int, parent: Int?) -> Int {
        containers.append(Container(kind: kind, line: row, parent: parent))
        return containers.count - 1
    }

    func ancestors(of row: Int) -> [Int] {
        var result: [Int] = []
        var node = rows[row].parent
        while let current = node {
            result.append(current)
            node = containers[current].parent
        }
        return result.reversed()
    }
}
