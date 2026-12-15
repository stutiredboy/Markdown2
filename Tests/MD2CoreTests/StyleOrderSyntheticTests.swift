import AppKit
import MD2Core
import WebKit
import XCTest
@testable import MD2App

@MainActor
private final class SyntheticDocument: NSObject, WKURLSchemeHandler {
    let page: URL
    let html: Data
    init(page: URL, html: String) { self.page = page; self.html = Data(html.utf8) }
    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else {
            task.didFailWithError(URLError(.unsupportedURL))
            return
        }
        let data: Data
        let kind: String
        if url == page {
            data = html
            kind = "text/html"
        } else if let asset = BundledWebAsset(url: url) {
            data = asset.data
            kind = asset.mimeType
        } else {
            task.didFailWithError(URLError(.unsupportedURL))
            return
        }
        task.didReceive(URLResponse(url: url, mimeType: kind, expectedContentLength: data.count, textEncodingName: "UTF-8"))
        task.didReceive(data)
        task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

@MainActor
final class StyleOrderSyntheticPage {
    let web: WKWebView
    let plan: DedicatedContentPlan
    let arguments: [String: Any]
    let stop = DispatchTime.now().uptimeNanoseconds + 6_000_000_000
    private let scheme: SyntheticDocument

    init(_ sample: PreviewCopySample, _ theme: DedicatedContentPlan.Theme, order: String, page: URL) throws {
        let html = MarkdownRenderer().render(DedicatedContentPlan.markdown(sample), assetMode: .appScheme).html
        let g = try XCTUnwrap(PreviewCopyDOM.hostStyles(gutter: MarkdownPreviewView.lineNumberGutterScript(showsLineNumbers: false),
                                                        search: PreviewTextSearch.script))
        let j = [PreviewBridgeStyleContract.tableResize, PreviewBridgeStyleContract.footnote]
        let author = try XCTUnwrap(PreviewCopyDOM.authorCSS(html))
        let typography = TypographySettings(fontSize: 16).previewCSS
        plan = DedicatedContentPlan(sample: sample, page: page, theme: theme)
        arguments = ["selector": sample.selector, "sample": sample.rawValue, "page": page.absoluteString,
                     "expected": plan.text, "author": author, "typography": typography, "hostStyles": g, "bridgeStyles": j,
                     "asset": BundledWebAsset.katexCSS.url.absoluteString, "keys": DedicatedContentPlan.fontKeys]
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let local = SyntheticDocument(page: page, html: html)
        self.scheme = local
        config.setURLSchemeHandler(local, forURLScheme: "md2-doc")
        config.setURLSchemeHandler(local, forURLScheme: BundledWebAsset.scheme)
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 420, height: 650), configuration: config)
        web.appearance = NSAppearance(named: theme == .dark ? .darkAqua : .aqua)
        web.load(URLRequest(url: page))
        while web.isLoading || web.url != page { try spin() }
        while try call("return document.readyState === 'complete'", [:]) as? Bool != true { try spin() }
        guard try call("""
            for (const content of sheets) {
                const style = document.createElement("style");
                style.textContent = content;
                document.head.append(style);
            }
            const typography = document.createElement("style");
            typography.id = "md2-typography"; typography.textContent = font;
            document.head.append(typography);
            const target = document.querySelector(selector), range = new Range();
            range.selectNodeContents(target);
            const selection = getSelection();
            selection.removeAllRanges(); selection.addRange(range);
            window.__md2TestCopy = {document, target, range, url: document.URL, start: range.startContainer,
                startOffset: range.startOffset, end: range.endContainer, endOffset: range.endOffset,
                text: target.firstChild, parent: target.parentElement};
            return selection.toString() === expected;
            """, ["sheets": order == "gj" ? g + j : j + g, "font": typography,
                   "selector": sample.selector, "expected": plan.text]) as? Bool == true
        else { throw ClipboardFault.context }
    }

    private func spin() throws {
        guard DispatchTime.now().uptimeNanoseconds < stop, web.window == nil, web.nextResponder == nil else { throw ClipboardFault.context }
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }

    func call(_ source: String, _ args: [String: Any]) throws -> Any {
        var returned: Result<Any, Error>?
        web.callAsyncJavaScript(source, arguments: args, in: nil, in: .page) { returned = $0 }
        while returned == nil { try spin() }
        guard case let .success(value)? = returned else { throw ClipboardFault.context }
        return value
    }

    func proof(_ mode: String) throws -> [String: String]? {
        try call(PreviewCopyDOM.probe, arguments.merging(["binding": mode]) { _, next in next }) as? [String: String]
    }

    func readProof(_ mode: String) throws -> DedicatedContentPlan {
        guard let info = try proof(mode), info["theme"] == plan.theme.rawValue,
              info["h"].map({ Data($0.utf8) }) == plan.h else { throw ClipboardFault.context }
        return plan
    }

    func swapBlocks() throws {
        guard try call("""
            const nodes = Array.from(document.querySelectorAll("head>style"));
            const g0 = nodes[1].textContent === g[0] ? 1 : 3;
            const j0 = g0 === 1 ? 5 : 1;
            const after = nodes.at(-1);
            if (g0 === 1) {
                nodes.slice(1, 5).forEach(node => document.head.insertBefore(node, after));
            } else {
                nodes.slice(j0, j0 + 2).forEach(node => document.head.insertBefore(node, after));
            }
            return true;
            """, ["g": arguments["hostStyles"]!]) as? Bool == true else { throw ClipboardFault.context }
    }
}

@MainActor
final class StyleOrderSyntheticTests: XCTestCase {
    func testAutolinkOriginalParagraphAndLaidOutEndpointsRemainBound() throws {
        for theme in DedicatedContentPlan.Theme.allCases {
            for order in ["gj", "jg"] {
                let page = URL(string: "md2-doc://document/\(UUID().uuidString)/index.html")!
                let fixture = try StyleOrderSyntheticPage(.link, theme, order: order, page: page)
                let accepted = try XCTUnwrap(fixture.proof("pin"))
                let measured = try fixture.call("""
                    const {text, range} = window.__md2TestCopy;
                    const rows = [...range.getClientRects()].filter(r => r.width > 0 && r.height > 0);
                    let first, previous;
                    for (let i = 0; i < text.length; ++i) {
                        const part = new Range();
                        part.setStart(text, i); part.setEnd(text, i + 1);
                        const rects = [...part.getClientRects()];
                        if (rects.length !== 1) return false;
                        const r = rects[0];
                        if (!(r.width > 0 && r.height > 0 && r.left >= 0 && r.right <= innerWidth &&
                              r.top >= 0 && r.bottom <= innerHeight)) return false;
                        if (previous && (r.top < previous.top || (r.top === previous.top && r.left < previous.left)))
                            return false;
                        first ??= r;
                        previous = r;
                    }
                    return text.length === 85 && first?.top === rows[0]?.top &&
                        previous?.top === rows.at(-1)?.top && first.top < previous.top &&
                        getSelection().getRangeAt(0) === range;
                    """, [:]) as? Bool
                XCTAssertEqual(measured, true)
                _ = try fixture.call("window.__md2TestCopy.target.parentNode.prepend(document.createTextNode('x')); return true;", [:])
                XCTAssertNil(try fixture.proof("audit"))
                _ = try fixture.call("window.__md2TestCopy.target.previousSibling.remove(); return true;", [:])
                XCTAssertEqual(try fixture.proof("audit"), accepted)
                XCTAssertNil(try fixture.proof("check"))
                for (change, restore) in [
                    ("a.removeAttribute('href')", "a.setAttribute('href', text.data)"),
                    ("a.href = 'https://wrong.test/'", "a.setAttribute('href', text.data)"),
                    ("a.setAttribute('style', 'opacity: 0')", "a.removeAttribute('style')"),
                    ("getSelection().setBaseAndExtent(a, 1, a, 0)", "getSelection().setBaseAndExtent(a, 0, a, 1)")
                ] {
                    let setup = "const {target: a, text} = window.__md2TestCopy; "
                    _ = try fixture.call(setup + change + "; return true;", [:])
                    XCTAssertNil(try fixture.proof("audit"))
                    _ = try fixture.call(setup + restore + "; return true;", [:])
                    XCTAssertEqual(try fixture.proof("audit"), accepted)
                }
            }
        }
    }

    func testTwelveFixedOriginsBindBothExactOrders() throws {
        let activationPolicy = NSApplication.shared.activationPolicy()
        defer { XCTAssertEqual(NSApplication.shared.activationPolicy(), activationPolicy) }
        var total = 0, rejections = 0
        for sample in PreviewCopySample.allCases {
            for theme in DedicatedContentPlan.Theme.allCases {
                for order in ["gj", "jg"] {
                    let page = URL(string: "md2-doc://document/\(UUID().uuidString)/index.html")!
                    let fixture = try StyleOrderSyntheticPage(sample, theme, order: order, page: page)
                    let accepted = try XCTUnwrap(fixture.proof("pin"))
                    XCTAssertEqual(accepted["order"], order)
                    XCTAssertEqual(accepted["theme"], theme.rawValue)
                    XCTAssertEqual(accepted["h"].map { Data($0.utf8) }, fixture.plan.h)
                    XCTAssertEqual(try fixture.proof("check"), accepted)
                    try fixture.swapBlocks()
                    XCTAssertEqual(try fixture.proof("audit")?["order"], order == "gj" ? "jg" : "gj")
                    XCTAssertNil(try fixture.proof("check"))
                    try fixture.swapBlocks()
                    XCTAssertEqual(try fixture.proof("audit"), accepted)
                    XCTAssertNil(try fixture.proof("check"))
                    total += 1
                    rejections += 2
                }
            }
        }
        XCTAssertEqual(total, 12)
        XCTAssertEqual(rejections, 24)
        print("MD2_621_GRID accepted=\(total) latentSwapStopped=\(rejections)")
    }
}
