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
        let style = declarations.map { "\($0): \($1);" }.joined(separator: " ")
        let opening = href.map { "<a href=\"\($0)\"" } ?? "<span"
        let element = opening + " style=\"" + style + "\">" + text + (href == nil ? "</span>" : "</a>")
        h = Data(element.utf8)
        wMain = Data(("<!DOCTYPE html><body dir=\"ltr\">" + element + "</body>").utf8)
    }

    func evidenceMatches(text: String, href: String?, page: URL) -> Bool {
        self.page == page && self.text == text && self.href == href && h.utf8IsPrintableASCII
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
