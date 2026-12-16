import AppKit

/// Validates self-generated Services references before any import.
/// The pasteboard policy compares actual item bytes directly.
enum PreviewRTFReference {
    @MainActor static func hosted(_ fixture: HostedRTFFixture,
                                  importHTML: (String) throws -> NSAttributedString?) throws -> Data {
        func build() throws -> Data {
            guard let full = try importHTML(fixture.html),
                  Data(full.string.utf8) == Data(fixture.paragraph.utf8)
                    || Data(full.string.utf8) == Data((fixture.paragraph + "\n").utf8),
                  NSMaxRange(fixture.selection) <= full.length else { throw ClipboardFault.preparation }
            let selected = full.attributedSubstring(from: fixture.selection)
            let whole = NSRange(location: 0, length: selected.length)
            guard Data(selected.string.utf8) == Data(fixture.text.utf8) else { throw ClipboardFault.preparation }
            var valid = true
            selected.enumerateAttributes(in: whole) { attrs, range, stop in
                let value = attrs[.link]
                let target = (value as? URL)?.absoluteString ?? value as? String
                valid = attrs[.attachment] == nil && target == fixture.href
                    && (fixture.href != nil ? range == whole : value == nil)
                stop.pointee = ObjCBool(!valid)
            }
            guard valid, let data = selected.rtf(from: whole),
                  matches(data, text: fixture.text, href: fixture.href) else { throw ClipboardFault.preparation }
            return data
        }
        let first = try build()
        guard try build() == first else { throw ClipboardFault.preparation }
        guard let href = fixture.href else { return first }
        guard let native = nativeAutolink(from: first, link: href), matches(native, text: fixture.text, href: nil)
        else { throw ClipboardFault.preparation }
        return native
    }

    /// Derive the unadjusted native selection's sole reference from the validated Services field.
    static func nativeAutolink(from service: Data, link: String) -> Data? {
        let service = Data(service)
        let literal = Data(link.utf8)
        let opening = Data(#"{\field{\*\fldinst{HYPERLINK ""#.utf8)
        let closing = Data(#""}}{\fldrslt "#.utf8)
        guard acceptsStructure(service, text: link, href: link),
              service.suffix(3) == Data("}}}".utf8),
              let group = service.range(of: opening + literal + closing),
              let target = service.range(of: literal),
              target.lowerBound == group.lowerBound + opening.count,
              let display = service.range(of: literal, in: target.upperBound..<service.endIndex),
              display.lowerBound >= group.upperBound, display.upperBound == service.endIndex - 3
        else { return nil }
        return service.prefix(group.lowerBound) + service[group.upperBound..<(service.endIndex - 2)]
    }

    static func matches(_ data: Data, text: String, href: String?) -> Bool {
        guard acceptsStructure(data, text: text, href: href),
              let decoded = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf],
                                                    documentAttributes: nil),
              Data(decoded.string.utf8) == Data(text.utf8) else { return false }
        let whole = NSRange(location: 0, length: decoded.length)
        var valid = true
        decoded.enumerateAttributes(in: whole) { attrs, range, _ in
            let value = attrs[.link]
            let actual = (value as? URL)?.absoluteString ?? value as? String
            valid = valid && attrs[.attachment] == nil && actual == href
                && (href != nil ? range == whole : value == nil)
        }
        return valid
    }

    static func acceptsStructure(_ data: Data, text: String, href: String?) -> Bool {
        guard !text.isEmpty, (1...65_536).contains(data.count),
              data.allSatisfy({ (32...126).contains($0) || $0 == 13 || $0 == 10 }) else { return false }
        var parser = Parser(bytes: Array(data))
        guard let root = parser.group(depth: 0), parser.index == data.count,
              root.first == .word("rtf", 1) else { return false }
        var header = Set<String>()
        var visible = ""
        var fields = 0
        for node in root.dropFirst() {
            switch node {
            case let .word(name, _):
                guard bodyWords.contains(name) else { return false }
            case let .text(value):
                visible += value
            case let .group(children):
                guard case let .word(name, nil)? = children.first else {
                    if visible.isEmpty, children.first == .star, children.dropFirst().first == .word("expandedcolortbl", nil),
                       fields == 0, header.insert("expandedcolortbl").inserted,
                       children.dropFirst(2).allSatisfy({ headerEntry($0, words: colorWords) }) { continue }
                    return false
                }
                if name == "field" {
                    guard fields == 0, visible.isEmpty, let href,
                          fullLink(children, title: text, href: href) else { return false }
                    fields += 1
                } else {
                    guard fields == 0, visible.isEmpty, header.insert(name).inserted else { return false }
                    switch name {
                    case "fonttbl":
                        guard fontTable(children.dropFirst()) else { return false }
                    case "colortbl":
                        guard children.dropFirst().allSatisfy({ headerEntry($0, words: colorWords) })
                        else { return false }
                    default: return false
                    }
                }
            case .star: return false
            }
        }
        return href == nil ? fields == 0 && visible == text : fields == 1 && visible.isEmpty
    }

    private static func fullLink(_ nodes: [Node], title: String, href: String) -> Bool {
        guard nodes.count == 3, case let .group(instruction) = nodes[1],
              instruction == [.star, .word("fldinst", nil), .group([.text("HYPERLINK \"\(href)\"")])],
              case let .group(result) = nodes[2], result.first == .word("fldrslt", nil) else { return false }
        var display = ""
        for node in result.dropFirst() {
            switch node {
            case let .word(name, _) where bodyWords.contains(name): break
            case let .text(value): display += value
            default: return false
            }
        }
        return display == title
    }

    private static func fontTable(_ entries: ArraySlice<Node>) -> Bool {
        guard let first = entries.first else { return false }
        if case .group = first {
            return entries.allSatisfy {
                guard case let .group(item) = $0 else { return false }
                return flatFonts(item[...], singleEntry: true)
            }
        }
        return flatFonts(entries, singleEntry: false)
    }

    private static func flatFonts(_ entries: ArraySlice<Node>, singleEntry: Bool) -> Bool {
        var reading = false
        var count = 0
        for token in entries {
            if !reading {
                guard case .word("f", .some) = token else { return false }
                reading = true
            } else if case let .text(name) = token {
                guard name.count > 1, name.hasSuffix(";"), !name.dropLast().contains(";") else { return false }
                reading = false
                count += 1
            } else {
                guard case let .word(key, _) = token, key != "f", fontWords.contains(key) else { return false }
            }
        }
        return !reading && count > 0 && (!singleEntry || count == 1)
    }

    private static func headerEntry(_ node: Node, words: Set<String>) -> Bool {
        switch node {
        case let .word(word, _): return words.contains(word)
        case let .text(value): return value.allSatisfy { $0 == ";" }
        default: return false
        }
    }

    private static let bodyWords: Set<String> = [
        "ansi", "ansicpg", "deff", "uc", "cocoartf", "cocoasubrtf", "cocoatextscaling", "cocoaplatform",
        "pard", "plain", "pardirnatural", "partightenfactor", "deftab", "pardeftab", "tx", "ql", "qr", "qc", "qj",
        "li", "ri", "fi", "sb", "sa", "sl", "slmult", "f", "fs", "fsmilli", "cf", "cb", "highlight", "cbpat",
        "b", "i", "ul", "ulnone", "ulc", "ulth", "strike", "expnd", "expndtw", "kerning",
        "outl", "strokewidth", "strokec", "nosupersub", "ltrch", "rtlch", "ltrpar", "CocoaLigature"
    ]
    private static let fontWords: Set<String> = [
        "f", "fnil", "fswiss", "froman", "fmodern", "fscript", "fdecor", "ftech", "fbidi", "fcharset", "fprq", "cpg"
    ]
    private static let colorWords: Set<String> = [
        "red", "green", "blue", "cssrgb", "csgray", "csgenericrgb", "cssrgba", "cspthree", "csgenericgray", "c"
    ]

    private indirect enum Node: Equatable {
        case group([Node]), word(String, Int?), text(String), star
    }

    private struct Parser {
        let bytes: [UInt8]
        var index = 0
        var current: UInt8? { index < bytes.count ? bytes[index] : nil }

        mutating func group(depth: Int) -> [Node]? {
            guard current == 123, depth < 12 else { return nil }
            index += 1
            var result: [Node] = []
            while let next = current {
                switch next {
                case 125:
                    index += 1
                    return result
                case 123:
                    guard let child = group(depth: depth + 1) else { return nil }
                    result.append(.group(child))
                case 92:
                    guard let word = control() else { return nil }
                    result.append(word)
                case 10, 13: index += 1
                default:
                    let start = index
                    while let byte = current, ![10, 13, 92, 123, 125].contains(byte) { index += 1 }
                    result.append(.text(String(decoding: bytes[start..<index], as: UTF8.self)))
                }
            }
            return nil
        }

        private func letter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }

        mutating func control() -> Node? {
            index += 1
            if current == 42 {
                index += 1
                return .star
            }
            let start = index
            while let byte = current, letter(byte) { index += 1 }
            guard index > start else { return nil }
            let name = String(decoding: bytes[start..<index], as: UTF8.self)
            let numberStart = index
            if current == 45 || current == 43 {
                index += 1
                guard let digit = current, (48...57).contains(digit) else { return nil }
            }
            while let digit = current, (48...57).contains(digit) { index += 1 }
            let value: Int?
            if index == numberStart {
                value = nil
            } else {
                guard let parsed = Int(String(decoding: bytes[numberStart..<index], as: UTF8.self)) else { return nil }
                value = parsed
            }
            if current == 32 { index += 1 }
            return .word(name, value)
        }
    }
}
