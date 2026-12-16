import Foundation

/// Pinned renderer and WebKit reference for the three approved selections.
/// No observed representation contributes to these bytes.
struct DedicatedContentPlan: Equatable {
    enum Theme: String, CaseIterable {
        case light, dark

        var ink: String { self == .light ? "rgb(31, 35, 40)" : "rgb(243, 244, 246)" }
        var paper: String { self == .light ? "rgb(255, 255, 255)" : "rgb(24, 24, 27)" }
        var codePaper: String { self == .light ? "rgb(246, 248, 250)" : "rgb(39, 39, 42)" }
        var accent: String { self == .light ? "rgb(37, 99, 235)" : "rgb(96, 165, 250)" }
    }

    static let hash = String(repeating: "0123456789abcdef", count: 4)
    static let link = "https://example.test/" + hash
    static let code = """
        Verify the checksum `\(hash)` before opening the document.

        | First column | Second column | Third column |
        | --- | --- | --- |
        | \(hash) | \(hash) | \(hash) |

        ```
        \(hash)\(hash)
        ```
        """

    static func markdown(_ sample: PreviewCopySample) -> String {
        switch sample {
        case .bare: hash
        case .link: link
        case .code: code
        }
    }

    static let fontKeys = [
        "font-family", "font-size", "font-style", "font-variant-caps", "font-weight",
        "letter-spacing", "orphans", "text-align", "text-indent", "text-transform",
        "white-space", "widows", "word-spacing", "-webkit-text-stroke-width"
    ]

    let sample: PreviewCopySample
    let page: URL
    let theme: Theme
    let text: String
    let href: String?
    let wMain: Data
    let h: Data
    private let declarations: [String: String]
    private static let archiveOpening = "<!DOCTYPE html><body dir=\"ltr\">"
    private static let archiveClosing = "</body>"

    init(sample: PreviewCopySample, page: URL, theme: Theme) {
        self.sample = sample
        self.page = page
        self.theme = theme
        text = sample == .link ? Self.link : Self.hash
        href = sample == .link ? Self.link : nil
        let font = sample == .code ? "SF Mono, Menlo, Consolas, monospace" : "-apple-system, BlinkMacSystemFont, sans-serif"
        let values = [font, sample == .code ? "14.4px" : "16px", "normal", "normal", "400", "normal",
                      "2", "start", "0px", "none", "normal", "2", "0px", "0px"]
        var declarations = sample == .link ? [("color", "var(--accent)"), ("text-decoration", "none")]
            : [("caret-color", theme.ink), ("color", theme.ink)]
        declarations += zip(Self.fontKeys, values).map { ($0, $1) }
        declarations.append(("background-color", sample == .code ? theme.codePaper : theme.paper))
        if sample != .link {
            declarations += [("text-decoration", "none"), ("display", "inline !important"), ("float", "none")]
        }
        self.declarations = Dictionary(uniqueKeysWithValues: declarations)
        let style = declarations.map { "\($0): \($1);" }.joined(separator: " ")
        let opening = href.map { "<a href=\"\($0)\"" } ?? "<span"
        let element = opening + " style=\"" + style + "\">" + text + (href == nil ? "</span>" : "</a>")
        h = Data(element.utf8)
        wMain = Data((Self.archiveOpening + element + Self.archiveClosing).utf8)
    }

    func matchesHostedLinkMarkup(_ bytes: Data, archive: Bool) -> Bool {
        guard sample == .link, text == Self.link, href == text,
              (1...131_072).contains(bytes.count), bytes.utf8IsPrintableASCII else { return false }
        let opening = (archive ? Self.archiveOpening : "") + "<a href=\"\(text)\" style=\""
        let closing = "\">\(text)</a>" + (archive ? Self.archiveClosing : "")
        let markup = String(decoding: bytes, as: UTF8.self)
        guard markup.hasPrefix(opening), markup.hasSuffix(closing),
              bytes.count >= opening.utf8.count + closing.utf8.count else { return false }
        let trim = CharacterSet(charactersIn: " ")
        let style = markup.dropFirst(opening.count).dropLast(closing.count).trimmingCharacters(in: trim)
        let body = style.last == ";" ? style.dropLast() : style[...]
        var seen = Set<String>()
        for declaration in body.split(separator: ";", omittingEmptySubsequences: false) {
            let pair = declaration.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { return false }
            let key = pair[0].trimmingCharacters(in: trim)
            let value = pair[1].trimmingCharacters(in: trim)
            guard seen.insert(key).inserted, let expected = declarations[key],
                  value == expected || (key == "color" && value == theme.accent) else { return false }
        }
        return seen.count == declarations.count
    }

    func evidenceMatches(text: String, href: String?, page: URL) -> Bool {
        self.page == page && self.text == text && self.href == href && h.utf8IsPrintableASCII
    }
}

struct HostedRTFFixture {
    let html: String
    let paragraph: String
    let selection: NSRange
    let text: String
    let href: String?

    init(sample: PreviewCopySample, theme: DedicatedContentPlan.Theme) {
        let hash = DedicatedContentPlan.hash
        let link = DedicatedContentPlan.link
        let prefix = sample == .code ? "Verify the checksum " : ""
        let suffix = sample == .code ? " before opening the document." : ""
        text = sample == .link ? link : hash
        href = sample == .link ? link : nil
        paragraph = prefix + text + suffix
        selection = NSRange(location: prefix.utf16.count, length: text.utf16.count)
        let content: String
        switch sample {
        case .bare: content = hash
        case .link: content = "<a href=\"\(link)\">\(link)</a>"
        case .code: content = "\(prefix)<code>\(hash)</code>\(suffix)"
        }
        html = """
            <!DOCTYPE html><html dir="ltr"><head><meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
            <style>
            html { color-scheme: \(theme.rawValue); font-size: 16px; }
            html, body { background-color: \(theme.paper); }
            body { margin: 0; color: \(theme.ink); font: 400 16px/1.68 -apple-system, BlinkMacSystemFont, sans-serif; }
            main { display: block; overflow-wrap: break-word; }
            p { margin: 0.85em 0; }
            a { color: \(theme.accent); text-decoration: none; }
            code { font-family: "SF Mono", Menlo, Consolas, monospace; font-size: 0.9em;
                background-color: \(theme.codePaper); padding: 0.12em 0.34em; border-radius: 5px;
                overflow-wrap: anywhere; }
            </style></head><body><main><p>\(content)</p></main></body></html>
            """
    }
}

/// Encode the closed Foundation binary plist layouts for the fixed archive.
/// Container order is explicit, independent of Swift Dictionary iteration.
enum HostedPreviewArchive {
    static func references(for plan: DedicatedContentPlan) throws -> Set<Data> {
        let fields: [(String, Node)] = [
            ("WebResourceURL", .ascii(plan.page.absoluteString)),
            ("WebResourceMIMEType", .ascii("text/html")),
            ("WebResourceTextEncodingName", .ascii("UTF-8")),
            ("WebResourceFrameName", .ascii("")),
            (DedicatedArchive.payload, .data(plan.wMain))
        ]
        let keys = DedicatedArchive.attachments.sorted()
        let mainOrders = permutations(fields)
        var references: Set<Data> = []
        for mask in 0..<4 {
            let attachments = keys.enumerated().compactMap { index, key in
                mask & (1 << index) == 0 ? nil : (key, Node.emptyArray)
            }
            for order in mainOrders {
                for root in permutations([(DedicatedArchive.main, Node.dictionary(order))] + attachments) {
                    var objects: [Data] = []
                    _ = append(.dictionary(root), to: &objects)
                    var bytes = Data("bplist00".utf8)
                    var offsets: [Int] = []
                    for object in objects {
                        offsets.append(bytes.count)
                        bytes.append(object)
                    }
                    let table = bytes.count
                    let width = integerWidth(table)
                    for offset in offsets { bytes.append(integer(offset, width: width)) }
                    bytes.append(contentsOf: [0, 0, 0, 0, 0, 0, UInt8(width), 1])
                    bytes.append(integer(objects.count, width: 8))
                    bytes.append(integer(0, width: 8))
                    bytes.append(integer(table, width: 8))
                    var structure = try DedicatedArchive(bytes)
                    try structure.validate()
                    references.insert(bytes)
                }
            }
        }
        guard !references.isEmpty, references.count <= 1320 else { throw ClipboardFault.preparation }
        return references
    }

    private indirect enum Node {
        case dictionary([(String, Node)])
        case ascii(String)
        case data(Data)
        case emptyArray
    }

    private static func append(_ node: Node, to objects: inout [Data]) -> UInt8 {
        let index = objects.count
        objects.append(Data())
        switch node {
        case .dictionary(let fields):
            let keys = fields.map { append(.ascii($0.0), to: &objects) }
            let values = fields.map { append($0.1, to: &objects) }
            objects[index] = Data([0xd0 + UInt8(fields.count)] + keys + values)
        case .ascii(let string):
            objects[index] = payload(0x50, Data(string.utf8))
        case .data(let data):
            objects[index] = payload(0x40, data)
        case .emptyArray:
            objects[index] = Data([0xa0])
        }
        return UInt8(index)
    }

    private static func payload(_ tag: UInt8, _ bytes: Data) -> Data {
        if bytes.count < 15 { return Data([tag + UInt8(bytes.count)]) + bytes }
        let width = integerWidth(bytes.count)
        return Data([tag + 15, 0x10 + UInt8(width.trailingZeroBitCount)])
            + integer(bytes.count, width: width) + bytes
    }

    private static func integerWidth(_ value: Int) -> Int {
        value <= 255 ? 1 : (value <= 65_535 ? 2 : 4)
    }

    private static func integer(_ value: Int, width: Int) -> Data {
        Data((0..<width).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }

    private static func permutations<T>(_ entries: [T]) -> [[T]] {
        guard !entries.isEmpty else { return [[]] }
        return entries.indices.flatMap { index in
            var remaining = entries
            let first = remaining.remove(at: index)
            return permutations(remaining).map { [first] + $0 }
        }
    }
}

private extension Data {
    var utf8IsPrintableASCII: Bool { allSatisfy { (32...126).contains($0) } }
}

/// Describes differences in a fixed synthetic sample without logging markup,
/// attribute values, source text, or a URL. Proof comparisons still use bytes.
struct PreviewCopyInspection {
    let fields: [String: String]?

    var rejection: String? {
        guard let fields else { return "phase=noProof" }
        guard let phase = fields["failure"] else { return nil }
        let predicate = fields["predicate"].map { " predicate=\($0)" } ?? ""
        let detail = fields["detail"].map { " \($0)" } ?? ""
        return "phase=\(phase)\(predicate)\(detail)"
    }

    var proof: [String: String]? {
        guard rejection == nil, var fields else { return nil }
        fields.removeValue(forKey: "computedEmpty")
        fields.removeValue(forKey: "styleEmpty")
        return fields
    }

    func htmlDifference(expected: Data) -> String? {
        guard let html = fields?["h"] else { return "phase=html attribute=missing" }
        let actual = Data(html.utf8)
        guard actual != expected else { return nil }
        let firstByte = zip(actual, expected).prefix { $0.0 == $0.1 }.count
        let detail = Self.firstAttribute(actual: html, expected: String(decoding: expected, as: UTF8.self))
        return "phase=html firstByte=\(firstByte) observedBytes=\(actual.count) expectedBytes=\(expected.count) "
            + detail + " computedEmpty=\(emptyProperties("computedEmpty")) styleEmpty=\(emptyProperties("styleEmpty"))"
    }

    private func emptyProperties(_ key: String) -> String {
        guard let value = fields?[key] else { return "unavailable" }
        let properties = value.split(separator: ",").map(String.init).filter { DedicatedContentPlan.fontKeys.contains($0) }
        return properties.isEmpty ? "none" : properties.joined(separator: ",")
    }

    private static func firstAttribute(actual: String, expected: String) -> String {
        let separator = " style=\""
        guard let actualStart = actual.range(of: separator), let expectedStart = expected.range(of: separator) else {
            return "attribute=styleBoundary"
        }
        let actualHead = actual[..<actualStart.lowerBound], expectedHead = expected[..<expectedStart.lowerBound]
        guard actualHead == expectedHead else {
            let element = actualHead.split(separator: " ").first == expectedHead.split(separator: " ").first
            return element && expectedHead.hasPrefix("<a ") ? "attribute=href" : "attribute=tagOrOpening"
        }
        let actualStyle = actual[actualStart.upperBound...].prefix { $0 != "\"" }
        let expectedStyle = expected[expectedStart.upperBound...].prefix { $0 != "\"" }
        guard !actualStyle.utf8.elementsEqual(expectedStyle.utf8) else { return "attribute=textOrClosingTag" }
        let observed = actualStyle.split(separator: ";")
        let pinned = expectedStyle.split(separator: ";")
        let index = zip(observed, pinned).prefix { $0.0.utf8.elementsEqual($0.1.utf8) }.count
        let observedName = propertyName(index < observed.count ? observed[index] : nil)
        let expectedName = propertyName(index < pinned.count ? pinned[index] : nil)
        let change: String
        if observedName == expectedName {
            change = "valueOrFormatting"
        } else if !observed.contains(where: { propertyName($0) == expectedName }) {
            change = expectedName == "none" ? "extraDeclaration" : "missingDeclaration"
        } else {
            change = "declarationOrderOrExtra"
        }
        return "attribute=style property=\(expectedName) observedProperty=\(observedName) difference=\(change)"
    }

    private static func propertyName(_ declaration: Substring?) -> String {
        guard let declaration else { return "none" }
        let name = declaration.prefix { $0 != ":" }.trimmingCharacters(in: .whitespaces)
        let localKeys = ["caret-color", "color", "background-color", "text-decoration", "display", "float"]
        return DedicatedContentPlan.fontKeys.contains(name) || localKeys.contains(name) ? name : "other"
    }
}
