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
