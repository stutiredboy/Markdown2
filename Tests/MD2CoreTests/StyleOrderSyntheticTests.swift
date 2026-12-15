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
    let label: String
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
        label = "sample=\(sample.rawValue) theme=\(theme.rawValue) order=\(order)"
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

    func inspection(_ mode: String) throws -> PreviewCopyInspection {
        let options: [String: Any] = ["binding": mode, "diagnose": true, "diagnoseDetails": true]
        let result = try call(PreviewCopyDOM.probe, arguments.merging(options) { _, next in next })
        return PreviewCopyInspection(fields: result as? [String: String])
    }

    func readProof(_ mode: String, transactionStage: String) throws -> DedicatedContentPlan {
        let inspected = try inspection(mode)
        let context = "MD2_621_FACTORY \(label) stage=\(transactionStage) binding=\(mode)"
        guard let info = inspected.proof else {
            print("\(context) \(inspected.rejection ?? "phase=proofShape")")
            throw ClipboardFault.context
        }
        guard info["theme"] == plan.theme.rawValue else {
            print("\(context) phase=theme")
            throw ClipboardFault.context
        }
        if let difference = inspected.htmlDifference(expected: plan.h) {
            print("\(context) \(difference)")
            throw ClipboardFault.context
        }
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
    private static let geometryCheck = """
        const checkGeometry = ({length, selectionRects, characterRects, width, height, sameRange}) => {
            const rows = selectionRects.filter(r => r.width > 0 && r.height > 0);
            let first, previous;
            for (let i = 0; i < length; ++i) {
                const rects = characterRects(i);
                if (rects.length !== 1)
                    return { condition: "characterRectCount", index: String(i), count: String(rects.length) };
                const r = rects[0];
                if (!(r.width > 0 && r.height > 0)) return { condition: "characterArea", index: String(i) };
                if (!(r.left >= 0 && r.right <= width && r.top >= 0 && r.bottom <= height))
                    return { condition: "characterVisibility", index: String(i) };
                if (previous && r.top < previous.top) return { condition: "characterLineOrder", index: String(i) };
                if (previous && r.top === previous.top && r.left < previous.left)
                    return { condition: "characterHorizontalOrder", index: String(i) };
                first ??= r;
                previous = r;
            }
            if (length !== 85) return { condition: "textLength", count: String(length) };
            if (first?.top !== rows[0]?.top) return { condition: "firstSelectionLine" };
            if (previous?.top !== rows.at(-1)?.top) return { condition: "lastSelectionLine" };
            if (!(first.top < previous.top)) return { condition: "endpointLineOrder" };
            if (!sameRange()) return { condition: "rangeIdentity" };
            return { condition: "ok" };
        };
        """

    func testAutolinkOriginalParagraphAndLaidOutEndpointsRemainBound() throws {
        for theme in DedicatedContentPlan.Theme.allCases {
            for order in ["gj", "jg"] {
                let page = URL(string: "md2-doc://document/\(UUID().uuidString)/index.html")!
                let fixture = try StyleOrderSyntheticPage(.link, theme, order: order, page: page)
                let pin = try fixture.inspection("pin")
                let accepted = try XCTUnwrap(pin.proof, "\(fixture.label) binding=pin \(pin.rejection ?? "phase=proofShape")")
                let measured = try fixture.call(Self.geometryCheck + "\n" + """
                    const {text, range} = window.__md2TestCopy;
                    return checkGeometry({
                        length: text.length, selectionRects: [...range.getClientRects()], width: innerWidth, height: innerHeight,
                        characterRects: i => {
                            const part = new Range();
                            part.setStart(text, i); part.setEnd(text, i + 1);
                            return [...part.getClientRects()];
                        },
                        sameRange: () => {
                            const selection = getSelection();
                            return selection && selection.rangeCount > 0 && selection.getRangeAt(0) === range;
                        }
                    });
                    """, [:]) as? [String: String]
                let condition = measured?["condition"] ?? "measurementShape"
                let index = measured?["index"] ?? "none"
                let count = measured?["count"] ?? "none"
                XCTAssertEqual(condition, "ok", "\(fixture.label) geometry characterIndex=\(index) count=\(count)")
                _ = try fixture.call("window.__md2TestCopy.target.parentNode.prepend(document.createTextNode('x')); return true;", [:])
                XCTAssertTrue(try fixture.proof("audit") == nil, "\(fixture.label) changed paragraph")
                _ = try fixture.call("window.__md2TestCopy.target.previousSibling.remove(); return true;", [:])
                XCTAssertTrue(try fixture.proof("audit") == accepted, "\(fixture.label) restored paragraph")
                XCTAssertTrue(try fixture.proof("check") == nil, "\(fixture.label) latent paragraph change")
                let mutations: [(String, String, String)] = [
                    ("missingHref", "a.removeAttribute('href')", "a.setAttribute('href', text.data)"),
                    ("changedHref", "a.href = 'https://wrong.test/'", "a.setAttribute('href', text.data)"),
                    ("hidden", "a.setAttribute('style', 'opacity: 0')", "a.removeAttribute('style')"),
                    ("reversed", "getSelection().setBaseAndExtent(a, 1, a, 0)", "getSelection().setBaseAndExtent(a, 0, a, 1)")
                ]
                for (example, change, restore) in mutations {
                    let setup = "const {target: a, text} = window.__md2TestCopy; "
                    _ = try fixture.call(setup + change + "; return true;", [:])
                    XCTAssertTrue(try fixture.proof("audit") == nil, "\(fixture.label) example=\(example)")
                    _ = try fixture.call(setup + restore + "; return true;", [:])
                    XCTAssertTrue(try fixture.proof("audit") == accepted, "\(fixture.label) restoredExample=\(example)")
                }
                print("MD2_621_AUTOLINK \(fixture.label) geometry=\(condition) rejectionChecks=\(1 + mutations.count)")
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
                    let pin = try fixture.inspection("pin")
                    let accepted = try XCTUnwrap(pin.proof, "\(fixture.label) binding=pin \(pin.rejection ?? "phase=proofShape")")
                    XCTAssertEqual(accepted["order"], order, fixture.label)
                    XCTAssertEqual(accepted["theme"], theme.rawValue, fixture.label)
                    XCTAssertEqual(accepted["h"].map { Data($0.utf8) }, fixture.plan.h,
                                   "\(fixture.label) \(pin.htmlDifference(expected: fixture.plan.h) ?? "")")
                    XCTAssertTrue(try fixture.proof("check") == accepted, fixture.label)
                    try fixture.swapBlocks()
                    XCTAssertEqual(try fixture.proof("audit")?["order"], order == "gj" ? "jg" : "gj")
                    XCTAssertTrue(try fixture.proof("check") == nil, "\(fixture.label) swapped order")
                    try fixture.swapBlocks()
                    XCTAssertTrue(try fixture.proof("audit") == accepted, "\(fixture.label) restored order")
                    XCTAssertTrue(try fixture.proof("check") == nil, "\(fixture.label) latent swap")
                    total += 1
                    rejections += 2
                }
            }
        }
        XCTAssertEqual(total, 12)
        XCTAssertEqual(rejections, 24)
        print("MD2_621_GRID accepted=\(total) latentSwapStopped=\(rejections)")
    }

    func testFixedHTMLDifferenceNamesTheFirstChangeWithoutPrintingValues() throws {
        let page = URL(string: "md2-doc://document/AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA/index.html")!
        for sample in PreviewCopySample.allCases {
            for theme in DedicatedContentPlan.Theme.allCases {
                let h = PreviewFactoryTests.independentHTML(sample, theme)
                let plan = DedicatedContentPlan(sample: sample, page: page, theme: theme)
                XCTAssertNil(PreviewCopyInspection(fields: ["h": h]).htmlDifference(expected: plan.h))
                let start = try XCTUnwrap(h.range(of: "orphans: 2; "))
                let offset = h[..<start.lowerBound].utf8.count
                let missing = h.replacingOccurrences(of: "orphans: 2; ", with: "")
                let report = PreviewCopyInspection(fields: ["h": missing, "computedEmpty": "orphans",
                                                           "styleEmpty": "orphans"])
                let difference = try XCTUnwrap(report.htmlDifference(expected: Data(h.utf8)))
                XCTAssertTrue(difference.contains("firstByte=\(offset) "))
                XCTAssertTrue(difference.contains("attribute=style property=orphans observedProperty=text-align difference=missingDeclaration"))
                XCTAssertTrue(difference.contains("computedEmpty=orphans styleEmpty=orphans"))
                XCTAssertFalse(difference.contains("https:") || difference.contains(plan.text))
                let differentValue = h.replacingOccurrences(of: "orphans: 2;", with: "orphans: 3;")
                let changed = PreviewCopyInspection(fields: ["h": differentValue])
                XCTAssertTrue(try XCTUnwrap(changed.htmlDifference(expected: plan.h))
                    .contains("property=orphans observedProperty=orphans difference=valueOrFormatting"))
                XCTAssertEqual(report.proof, ["h": missing])
            }
        }
    }

    func testAutolinkGeometryDiagnosticsKeepEachPredicateIndependent() throws {
        let page = URL(string: "md2-doc://document/AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA/index.html")!
        let fixture = try StyleOrderSyntheticPage(.link, .light, order: "gj", page: page)
        let result = try fixture.call(Self.geometryCheck + "\n" + """
            const rect = i => {
                const left = 2 * (i < 40 ? i : i - 40), top = i < 40 ? 0 : 12;
                return { left, top, right: left + 2, bottom: top + 10, width: 2, height: 10 };
            };
            const valid = {
                length: 85, selectionRects: [rect(0), rect(40)], width: 420, height: 650,
                characterRects: i => [rect(i)], sameRange: () => true
            };
            const run = changes => checkGeometry({...valid, ...changes}).condition;
            const replace = (index, rects) => i => i === index ? rects : [rect(i)];
            return {
                valid: run({}),
                rectCount: run({characterRects: replace(4, [rect(4), rect(4)])}),
                area: run({characterRects: replace(4, [{...rect(4), width: 0}])}),
                visibility: run({characterRects: replace(4, [{...rect(4), right: 421}])}),
                lineOrder: run({characterRects: replace(41, [rect(0)])}),
                horizontalOrder: run({characterRects: replace(4, [rect(0)])}),
                length: run({length: 84}),
                firstLine: run({selectionRects: [rect(40), rect(40)]}),
                lastLine: run({selectionRects: [rect(0), rect(0)]}),
                endpointOrder: run({selectionRects: [rect(0)], characterRects: () => [rect(0)]}),
                identity: run({sameRange: () => false})
            };
            """, [:]) as? [String: String]
        let expected: [String: String] = [
            "valid": "ok", "rectCount": "characterRectCount", "area": "characterArea",
            "visibility": "characterVisibility", "lineOrder": "characterLineOrder",
            "horizontalOrder": "characterHorizontalOrder", "length": "textLength",
            "firstLine": "firstSelectionLine", "lastLine": "lastSelectionLine",
            "endpointOrder": "endpointLineOrder", "identity": "rangeIdentity"
        ]
        XCTAssertEqual(result, expected)
    }

    func testDetailedProbeKeepsLegacyRejectionAndProofShapes() throws {
        let page = URL(string: "md2-doc://document/AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA/index.html")!
        let fixture = try StyleOrderSyntheticPage(.bare, .light, order: "gj", page: page)
        let invalidPage = "md2-doc://document/BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB/index.html"
        let invalid = fixture.arguments.merging(["page": invalidPage]) { _, value in value }
        XCTAssertTrue(try fixture.call(PreviewCopyDOM.probe, invalid) is NSNull)
        let legacy = invalid.merging(["diagnose": true]) { _, value in value }
        XCTAssertEqual(try fixture.call(PreviewCopyDOM.probe, legacy) as? [String: String], ["failure": "pageRange"])
        let detailed = legacy.merging(["diagnoseDetails": true]) { _, value in value }
        XCTAssertEqual(try fixture.call(PreviewCopyDOM.probe, detailed) as? [String: String],
                       ["failure": "pageRange", "predicate": "pageIdentity"])
        let audited = try fixture.proof("audit")
        let inspected = try fixture.inspection("audit")
        XCTAssertTrue(inspected.proof == audited)
        XCTAssertNil(inspected.rejection)
    }
}
