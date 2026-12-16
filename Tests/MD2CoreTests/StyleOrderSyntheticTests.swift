import AppKit
import MD2Core
import WebKit
import XCTest
@testable import MD2App

enum OffscreenPreviewReference: String {
    case two, omittedTwo, auto, unproved

    init?(evidence: [String: Any]) {
        guard let initial = evidence["initial"] as? [String],
              initial == evidence["reset"] as? [String],
              evidence["resetWritten"] as? Bool == true,
              evidence["parentIsTwo"] as? Bool == true,
              let full = evidence["twoFull"] as? Bool,
              let absent = evidence["twoAbsent"] as? Bool, full != absent
        else { return nil }
        if initial == ["2", "2"] {
            self = full ? .two : .omittedTwo
        } else if initial == ["auto", "auto"] && full && evidence["autoAbsent"] as? Bool == true {
            self = .auto
        } else {
            return nil
        }
    }

    @MainActor static func measure() throws -> Self {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 420, height: 650), configuration: config)
        let deadline = DispatchTime.now().uptimeNanoseconds + 6_000_000_000
        func spin() throws {
            guard DispatchTime.now().uptimeNanoseconds < deadline, web.window == nil, web.nextResponder == nil
            else { throw ClipboardFault.context }
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        web.loadHTMLString("""
            <!doctype html><html><head>
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
            </head><body></body></html>
            """, baseURL: nil)
        while web.isLoading || web.url == nil { try spin() }
        var result: Result<Any, Error>?
        web.callAsyncJavaScript(PreviewCopyDOM.fragmentationEnvironment, arguments: [:], in: nil, in: .page) { result = $0 }
        while result == nil { try spin() }
        guard case let .success(value)? = result, let evidence = value as? [String: Any] else {
            print("MD2_OFFSCREEN_OBSERVATION environment=unproved reason=probe")
            return .unproved
        }
        if let reference = Self(evidence: evidence) { return reference }
        let marks = ["resetWritten", "parentIsTwo", "twoFull", "twoAbsent", "autoAbsent"].map { name in
            "\(name)=\((evidence[name] as? Bool).map(String.init) ?? "unavailable")"
        }.joined(separator: " ")
        print("MD2_OFFSCREEN_OBSERVATION environment=unproved initial=\(evidence["initialShape"] as? String ?? "unavailable") "
              + "reset=\(evidence["resetShape"] as? String ?? "unavailable") \(marks)")
        return .unproved
    }
}

struct OffscreenPreviewValidation {
    let reference: OffscreenPreviewReference
    let plan: DedicatedContentPlan

    @MainActor var expectedHTML: Data {
        reference == .auto ? Data(PreviewFactoryTests.independentOffscreenAutoHTML(plan.sample, plan.theme).utf8) : plan.h
    }

    var arguments: [String: Any] {
        ["offscreenFixture": true, "fixtureReference": reference.rawValue, "fixtureAssetCSS": BundledWebAsset.katexCSS.text]
    }

    @MainActor func inspect(_ raw: Any, diagnose: Bool, detailed: Bool) -> PreviewCopyInspection {
        guard var fields = raw as? [String: String], fields["failure"] == nil else {
            return PreviewCopyInspection(fields: raw as? [String: String])
        }
        func failed(_ predicate: String, _ detail: String? = nil) -> PreviewCopyInspection {
            guard diagnose else { return PreviewCopyInspection(fields: nil) }
            var report = ["failure": "html"]
            if detailed {
                report["predicate"] = predicate
                report["detail"] = detail
            }
            return PreviewCopyInspection(fields: report)
        }
        guard reference != .unproved, fields.removeValue(forKey: "fixtureReference") == reference.rawValue
        else { return failed("fixtureReference") }
        let control = fields.removeValue(forKey: "fixtureControl")
        if reference == .auto {
            guard let control else { return failed("fixtureControl") }
            let inspection = PreviewCopyInspection(fields: ["h": control])
            if let detail = inspection.htmlDifference(expected: plan.h) { return failed("fixtureControl", detail) }
        } else if control != nil {
            return failed("fixtureControl")
        }
        let inspection = PreviewCopyInspection(fields: fields)
        if let detail = inspection.htmlDifference(expected: expectedHTML) { return failed("fixtureModel", detail) }
        guard let proof = inspection.proof, Set(proof.keys) == ["h", "theme", "order"],
              proof["theme"] == plan.theme.rawValue, ["gj", "jg"].contains(proof["order"] ?? "")
        else { return failed("fixtureProofShape") }
        return inspection
    }
}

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
    let validation: OffscreenPreviewValidation
    let arguments: [String: Any]
    let label: String
    let stop: UInt64
    private let hostedCode: Bool
    private let scheme: SyntheticDocument

    init(_ sample: PreviewCopySample, _ theme: DedicatedContentPlan.Theme, order: String, page: URL,
         hostedCode: Bool = false) throws {
        let reference = hostedCode ? .two : try OffscreenPreviewReference.measure()
        self.hostedCode = hostedCode
        stop = DispatchTime.now().uptimeNanoseconds + 6_000_000_000
        let html = MarkdownRenderer().render(DedicatedContentPlan.markdown(sample), assetMode: .appScheme).html
        let g = try XCTUnwrap(PreviewCopyDOM.hostStyles(gutter: MarkdownPreviewView.lineNumberGutterScript(showsLineNumbers: false),
                                                        search: PreviewTextSearch.script))
        let j = [PreviewBridgeStyleContract.tableResize, PreviewBridgeStyleContract.footnote]
        let author = try XCTUnwrap(PreviewCopyDOM.authorCSS(html))
        let typography = TypographySettings(fontSize: 16).previewCSS
        plan = DedicatedContentPlan(sample: sample, page: page, theme: theme)
        validation = OffscreenPreviewValidation(reference: reference, plan: plan)
        label = "sample=\(sample.rawValue) theme=\(theme.rawValue) order=\(order)"
        arguments = ["selector": sample.selector, "sample": sample.rawValue, "page": page.absoluteString,
                     "expected": plan.text, "author": author, "typography": typography, "hostStyles": g, "bridgeStyles": j,
                     "asset": BundledWebAsset.katexCSS.url.absoluteString, "keys": DedicatedContentPlan.fontKeys]
            .merging(hostedCode ? ["hostedCodeProof": true] : validation.arguments) { _, next in next }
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
            if (codeText) {
                range.setStart(target.firstChild, 0);
                range.setEnd(target.firstChild, 64);
            } else {
                range.selectNodeContents(target);
            }
            const selection = getSelection();
            selection.removeAllRanges(); selection.addRange(range);
            window.__md2TestCopy = {document, target, range, url: document.URL, start: range.startContainer,
                startOffset: range.startOffset, end: range.endContainer, endOffset: range.endOffset,
                text: target.firstChild, parent: target.parentElement};
            return selection.toString() === expected;
            """, ["sheets": order == "gj" ? g + j : j + g, "font": typography,
                   "selector": sample.selector, "expected": plan.text, "codeText": hostedCode]) as? Bool == true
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
        try inspect(mode, diagnose: false).proof
    }

    func inspection(_ mode: String) throws -> PreviewCopyInspection {
        try inspect(mode, diagnose: true)
    }

    private func inspect(_ mode: String, diagnose: Bool) throws -> PreviewCopyInspection {
        let options: [String: Any] = ["binding": mode, "diagnose": diagnose, "diagnoseDetails": diagnose]
        let result = try call(PreviewCopyDOM.probe, arguments.merging(options) { _, next in next })
        if hostedCode { return PreviewCopyInspection(fields: result as? [String: String]) }
        return validation.inspect(result, diagnose: diagnose, detailed: diagnose)
    }

    func readProof(_ mode: String, transactionStage: String) throws -> DedicatedContentPlan {
        let inspected = try inspection(mode)
        let context = "MD2_621_FACTORY \(label) stage=\(transactionStage) binding=\(mode)"
        guard let info = inspected.proof else {
            print("\(context) \(inspected.rejection ?? "phase=proofShape")")
            throw ClipboardFault.context
        }
        guard info["theme"] == plan.theme.rawValue else { throw ClipboardFault.context }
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
        const checkGeometry = ({length, selectionRects, characterRects, caretRects, textSliceRects,
                                width, height, sameRange, lineStart}) => {
            const area = r => r.width > 0 && r.height > 0;
            const visible = r => r.left >= 0 && r.right <= width && r.top >= 0 && r.bottom <= height;
            const rows = selectionRects.filter(area);
            const rect = r => [r.left, r.right, r.top, r.bottom, r.width, r.height];
            const same = (actual, expected) => Array.isArray(actual) && actual.length === expected.length
                && actual.every((row, i) => Array.isArray(row) && row.length === expected[i].length
                    && row.every((value, j) => value === expected[i][j]));
            const onRow = (r, row) => r.top === row.top && r.bottom === row.bottom;
            const checkedLineStart = (marker, current, b) => {
                if (!lineStart?.stable || !sameRange() || lineStart.boundary?.b !== b
                    || lineStart.boundary?.side !== "previous" || !lineStart.ranges
                    || b < 1 || b + 1 >= length || rows.length !== 2 || selectionRects.length !== 2)
                    return false;

                const [before, after] = rows;
                const consistent = r => visible(r) && r.height > 0 && r.height === r.bottom - r.top
                    && r.width === r.right - r.left;
                if (!rows.every(consistent) || before.bottom > after.top || !onRow(marker, before)
                    || marker.width !== 0 || marker.left !== marker.right || !consistent(marker))
                    return false;
                const letters = [];
                for (let i = 0; i < length; ++i) {
                    const parts = characterRects(i);
                    const drawn = i === b ? parts.filter(area) : parts;
                    if (drawn.length !== 1 || !area(drawn[0]) || !consistent(drawn[0])
                        || !onRow(drawn[0], i < b ? before : after))
                        return false;
                    letters.push(drawn[0]);
                }

                const left = letters[b - 1], following = letters[b + 1], last = letters[length - 1];
                // The marker has no ink. Its x must be on the last glyph of
                // the prior line; its identity comes from changing the Range
                // start, not from declaring any two measured edges equal.
                if (!(letters[0].left === before.left && left.left < marker.left
                    && marker.left <= left.right && left.right <= before.right
                    && current.left === after.left && current.left < following.left
                    && following.left <= current.right && last.right <= after.right))
                    return false;

                const caret = r => [r.left, r.left, r.top, r.bottom, 0, r.height];
                const {ranges} = lineStart;
                const remainder = [following.left, last.right, after.top, after.bottom,
                    last.right - following.left, after.height];
                return same(lineStart.fullText, rows.map(rect))
                    && same(ranges.left, [rect(left)])
                    && same(characterRects(b).map(rect), [rect(marker), rect(current)])
                    && same(ranges.right, [rect(marker), rect(current)])
                    && same(ranges.crossing, [rect(left), rect(current)])
                    && same(ranges.prefix, [rect(before)])
                    && same(ranges.suffix, [rect(marker), rect(after)])
                    && same(ranges.suffixAfter, [remainder])
                    && same(ranges.caretBefore, [caret(left)])
                    && same(ranges.caret, [caret(current)])
                    && same(ranges.caretAfter, [caret(following)]);
            };
            const wrapBoundary = (marker, character, index) => {
                if (!(marker.width === 0 && marker.left === marker.right && marker.height > 0 && visible(marker)))
                    return {matched: false, markerShape: "invalid"};
                const details = {markerShape: "valid"};
                for (const move of [-1, 1]) {
                    const side = move < 0 ? "previousBoundary" : "nextBoundary";
                    const nearby = index + move;
                    if (nearby < 0 || nearby >= length) {
                        details[side] = "noNeighbor";
                        continue;
                    }
                    const adjacentRects = characterRects(nearby);
                    if (adjacentRects.length !== 1 || !area(adjacentRects[0]) || !visible(adjacentRects[0])) {
                        details[side] = "neighborCount:" + adjacentRects.length +
                            ",effective:" + adjacentRects.filter(r => area(r) && visible(r)).length;
                        continue;
                    }
                    const adjacent = adjacentRects[0];
                    const earlier = move < 0;
                    const edge = earlier ? "right" : "left";
                    const line = earlier ? adjacent.top < character.top : adjacent.top > character.top;
                    const top = marker.top === adjacent.top, bottom = marker.bottom === adjacent.bottom;
                    const characterEdge = marker.left === adjacent[edge];
                    const rowBounds = rows.filter(row => row.top === marker.top && row.bottom === marker.bottom);
                    const selectionEdge = rowBounds.some(row => row[edge] === marker.left);
                    if (line && top && bottom && characterEdge && selectionEdge) return {matched: true};
                    details[side] = "line:" + Number(line) + ",top:" + Number(top) + ",bottom:" + Number(bottom) +
                        ",characterEdge:" + Number(characterEdge) + ",rowBounds:" + rowBounds.length +
                        ",selectionEdge:" + Number(selectionEdge);
                    if (line && top && bottom) {
                        details[side + "Offsets"] = "character:" + String(marker.left - adjacent[edge]) +
                            ",selectionLeft:" + rowBounds.map(row => marker.left - row.left).join("/") +
                            ",selectionRight:" + rowBounds.map(row => marker.left - row.right).join("/");
                    }
                }
                if (caretRects) {
                    const endpoint = offset => {
                        const rects = caretRects(offset);
                        const onRow = rects.filter(r => r.top === marker.top && r.bottom === marker.bottom);
                        return rects.length + ":" + onRow.map(r => marker.left - r.left).join("/");
                    };
                    details.markerOffsets = "start:" + endpoint(index) + ",end:" + endpoint(index + 1);
                }
                if (textSliceRects && index > 0) {
                    // Independently measure noncollapsed ranges ending and
                    // starting at this text offset. Neither is the Selection.
                    const onMarkerLine = r => area(r) && r.top === marker.top && r.bottom === marker.bottom;
                    const prefix = textSliceRects(0, index).filter(onMarkerLine);
                    const suffix = textSliceRects(index, length).filter(onMarkerLine);
                    details.textSliceEdges = "prefixEnd:" + prefix.length + ":" +
                        prefix.map(r => marker.left - r.right).join("/") +
                        ",suffixStart:" + suffix.length + ":" + suffix.map(r => marker.left - r.left).join("/");
                }
                return {matched: false, ...details};
            };
            let first, previous;
            let normalizedBoundaries = 0;
            let checkedLineStarts = 0;
            for (let i = 0; i < length; ++i) {
                const rects = characterRects(i);
                let r;
                if (rects.length === 1) {
                    r = rects[0];
                } else {
                    const effective = rects.filter(area);
                    const markers = rects.filter(rect => rect.width === 0 && rect.height > 0);
                    const boundary = rects.length === 2 && effective.length === 1 && markers.length === 1
                        ? wrapBoundary(markers[0], effective[0], i) : {matched: false};
                    const {matched, ...detail} = boundary;
                    const proved = !matched && rects.length === 2 && effective.length === 1 && markers.length === 1
                        && checkedLineStart(markers[0], effective[0], i);
                    if (!matched && !proved) {
                        return { condition: "characterRectCount", index: String(i), count: String(rects.length),
                            positive: String(effective.length), zeroWidth: String(markers.length),
                            outside: String(rects.filter(rect => !visible(rect)).length), ...detail };
                    }
                    r = effective[0];
                    ++normalizedBoundaries;
                    if (proved) ++checkedLineStarts;
                }
                if (!area(r)) return { condition: "characterArea", index: String(i) };
                if (!visible(r)) return { condition: "characterVisibility", index: String(i) };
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
            return { condition: "ok", normalizedBoundaries: String(normalizedBoundaries),
                checkedLineStarts: String(checkedLineStarts) };
        };
        """

    private static func boundaryDetail(_ measurement: [String: String]) -> String {
        ["condition", "index", "count", "positive", "zeroWidth", "outside", "markerShape",
         "previousBoundary", "nextBoundary", "previousBoundaryOffsets", "nextBoundaryOffsets",
         "markerOffsets", "textSliceEdges", "normalizedBoundaries", "checkedLineStarts"]
            .compactMap { name in measurement[name].map { "\(name)=\($0)" } }.joined(separator: " ")
    }

    private static let boundaryEvidence = """
        const rawRects = rects => rects.map(r => [r.left, r.right, r.top, r.bottom, r.width, r.height]);
        const boundaryRanges = (b, length, slice) => {
            const read = (start, end) => start >= 0 && end <= length ? rawRects(slice(start, end)) : null;
            return {left: read(b - 1, b), right: read(b, b + 1), crossing: read(b - 1, b + 1),
                prefix: read(0, b), suffix: read(b, length), suffixAfter: b + 1 < length ? read(b + 1, length) : null,
                caretBefore: read(b - 1, b - 1), caret: read(b, b), caretAfter: read(b + 1, b + 1)};
        };
        const markerBoundary = (i, characters, width, height) => {
            const visible = r => r.left >= 0 && r.right <= width && r.top >= 0 && r.bottom <= height;
            const area = r => r.width > 0 && r.height > 0;
            const rects = characters(i), markers = rects.filter(r => r.width === 0 && r.left === r.right
                && r.height > 0 && visible(r));
            const effective = rects.filter(r => area(r) && visible(r));
            if (rects.length !== 2 || markers.length !== 1 || effective.length !== 1) return null;
            const [m] = markers, [current] = effective;
            const sides = [-1, 1].filter(step => {
                const adjacent = characters(i + step);
                if (adjacent.length !== 1) return false;
                const [r] = adjacent;
                return area(r) && visible(r) && r.top === m.top && r.bottom === m.bottom
                    && (step < 0 ? r.top < current.top : r.top > current.top);
            });
            if (sides.length !== 1) return null;
            return sides[0] < 0 ? {b: i, side: "previous"} : {b: i + 1, side: "next"};
        };
        """

    static let geometryObservation = geometryCheck + "\n" + boundaryEvidence + "\n" + """
        const saved = window.__md2TestCopy;
        if (!saved) return {condition: "rangeIdentity", stable: "false"};
        const {target, text, range} = saved;
        const viewport = () => [innerWidth, innerHeight, document.documentElement.clientWidth,
            scrollX, scrollY, devicePixelRatio, ...(visualViewport
                ? [visualViewport.scale, visualViewport.offsetLeft, visualViewport.offsetTop] : [null, null, null])];
        const ancestors = [];
        for (let node = target; node; node = node.parentElement) ancestors.push(node);
        const styles = () => ancestors.map(node => {
            const s = getComputedStyle(node);
            return [s.fontFamily, s.fontSize, s.fontWeight, s.lineHeight, s.letterSpacing, s.wordSpacing,
                s.overflowWrap, s.direction, s.writingMode, s.zoom, s.transform];
        });
        const identity = () => {
            const selection = getSelection();
            return saved === window.__md2TestCopy && document === saved.document && document.URL === saved.url
                && target === document.querySelector(selector) && target.parentElement === saved.parent
                && target.firstChild === text && target.childNodes.length === 1
                && text.nodeType === Node.TEXT_NODE && text.data === expected && text.length === 85
                && target.getAttribute("href") === expected
                && range.startContainer === target && range.endContainer === target
                && range.startOffset === 0 && range.endOffset === 1
                && selection?.rangeCount === 1 && selection.getRangeAt(0) === range
                && selection.anchorNode === target && selection.anchorOffset === 0
                && selection.focusNode === target && selection.focusOffset === 1 && selection.toString() === expected;
        };
        const ownedBefore = identity(), viewBefore = viewport(), stylesBefore = styles();
        const selectionRects = [...range.getClientRects()];
        const textSlices = new Map();
        const slice = (start, end) => {
            const key = start * (text.length + 1) + end;
            if (!textSlices.has(key)) {
                const part = new Range();
                part.setStart(text, start); part.setEnd(text, end);
                textSlices.set(key, [...part.getClientRects()]);
            }
            return textSlices.get(key);
        };
        const characterRects = i => i >= 0 && i < text.length ? slice(i, i + 1) : [];
        const characters = Array.from({length: text.length}, (_, i) => characterRects(i));
        const firstExtra = characters.findIndex(rects => rects.length !== 1);
        let boundary = firstExtra < 0 ? null
            : markerBoundary(firstExtra, characterRects, viewBefore[0], viewBefore[1]);
        if (firstExtra < 0) {
            const b = characters.findIndex((rects, i) => i > 0 && rects.some(r => r.width > 0 &&
                characters[i - 1].some(previous => previous.width > 0 && previous.top < r.top)));
            if (b > 0) boundary = {b, side: "lineTransition"};
        }
        const ranges = boundary && boundaryRanges(boundary.b, text.length, slice);
        const selection = rawRects(selectionRects), fullText = rawRects(slice(0, text.length));
        const element = rawRects([...target.getClientRects()]);
        const ownedAfter = identity(), viewAfter = viewport();
        const lastSelection = rawRects([...range.getClientRects()]);
        const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
        const stableRects = same(selection, lastSelection), stableViewport = same(viewBefore, viewAfter);
        const stableStyle = same(stylesBefore, styles());
        const stable = ownedBefore && ownedAfter && stableRects && stableViewport && stableStyle;
        const noZoomOrTransform = stylesBefore.every(s =>
            (s[9] === "1" || s[9] === "normal") && s[10] === "none");
        const measured = checkGeometry({length: text.length, selectionRects, characterRects,
            caretRects: i => slice(i, i), textSliceRects: slice, width: viewBefore[0], height: viewBefore[1],
            lineStart: {boundary, ranges, fullText, stable: stable && noZoomOrTransform},
            sameRange: () => {
                const selection = getSelection();
                return selection && selection.rangeCount > 0 && selection.getRangeAt(0) === range;
            }
        });
        const evidence = {condition: measured.condition, ownedBefore, ownedAfter, stableRects,
            stableViewport, stableStyle, noZoomOrTransform,
            checkedLineStarts: Number(measured.checkedLineStarts ?? 0),
            viewport: viewBefore, viewportAfter: viewAfter, selection, lastSelection, fullText, element,
            characters: characters.map(rawRects), boundary, ranges};
        return {...measured, stable: String(stable), observation: JSON.stringify(evidence)};
        """

    static func reportGeometry(_ measurement: [String: String], host: String, label: String, web: WKWebView) {
        let build = Bundle(for: WKWebView.self).object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let version = build.flatMap { value in
            value.range(of: #"^[0-9.]+$"#, options: .regularExpression) == nil ? nil : value
        }
        let header = "MD2_LINK_GEOMETRY host=\(host) \(label) zoom=\(web.pageZoom) webkit=\(version ?? "unknown")"
        // Keep each ASCII record below the pipe's atomic-write limit. Other
        // suites can emit test output while this read-only snapshot is logged.
        let bytes = Array((measurement["observation"] ?? "null").utf8)
        let chunkSize = 320
        let count = (bytes.count + chunkSize - 1) / chunkSize
        for part in 0..<count {
            let start = part * chunkSize
            let fragment = String(decoding: bytes[start..<min(bytes.count, start + chunkSize)], as: UTF8.self)
            FileHandle.standardOutput.write(Data("\(header) part=\(part + 1)/\(count) \(fragment)\n".utf8))
        }
    }

    private func measureAutolink(_ fixture: StyleOrderSyntheticPage) throws -> [String: String]? {
        try fixture.call(Self.geometryObservation, ["selector": PreviewCopySample.link.selector,
                                                    "expected": fixture.plan.text]) as? [String: String]
    }

    func testAutolinkOriginalParagraphAndLaidOutEndpointsRemainBound() throws {
        for theme in DedicatedContentPlan.Theme.allCases {
            for order in ["gj", "jg"] {
                let page = URL(string: "md2-doc://document/\(UUID().uuidString)/index.html")!
                let fixture = try StyleOrderSyntheticPage(.link, theme, order: order, page: page)
                let pin = try fixture.inspection("pin")
                let accepted = try XCTUnwrap(pin.proof, "\(fixture.label) binding=pin \(pin.rejection ?? "phase=proofShape")")
                let measured = try measureAutolink(fixture)
                let condition = measured?["condition"] ?? "measurementShape"
                Self.reportGeometry(measured ?? [:], host: "synthetic", label: fixture.label, web: fixture.web)
                XCTAssertEqual(condition, "ok", "\(fixture.label) geometry \(Self.boundaryDetail(measured ?? [:]))")
                XCTAssertEqual(measured?["stable"], "true", "\(fixture.label) read-only link observation")
                XCTAssertEqual(try fixture.proof("check"), accepted, "\(fixture.label) binding after measurement")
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
                print("MD2_621_AUTOLINK \(fixture.label) geometry=\(condition) rejectionChecks=\(1 + mutations.count) normalizedBoundaries=\(measured?["normalizedBoundaries"] ?? "none") checkedLineStarts=\(measured?["checkedLineStarts"] ?? "none")")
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
                    XCTAssertTrue(accepted["h"].map { Data($0.utf8) } == fixture.validation.expectedHTML,
                                  "\(fixture.label) \(pin.htmlDifference(expected: fixture.validation.expectedHTML) ?? "")")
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
        for theme in DedicatedContentPlan.Theme.allCases {
            for order in ["gj", "jg"] {
                let page = URL(string: "md2-doc://document/\(UUID().uuidString)/index.html")!
                let fixture = try StyleOrderSyntheticPage(.code, theme, order: order, page: page, hostedCode: true)
                let inspect = try fixture.inspection("pin")
                let proof = try XCTUnwrap(inspect.proof, "\(fixture.label) hosted code \(inspect.rejection ?? "")")
                XCTAssertEqual(Set(proof.keys), ["theme", "h", "order"])
                XCTAssertEqual(proof["theme"], theme.rawValue)
                XCTAssertEqual(proof["order"], order)
                XCTAssertEqual(proof["h"].map { Data($0.utf8) }, fixture.plan.h)
                XCTAssertEqual(try fixture.proof("check"), proof)
                for selector in ["td", "pre code", "main p", "shortened"] {
                    XCTAssertEqual(try fixture.call("""
                        const proof = window.__md2TestCopy, selection = getSelection(), replacement = new Range();
                        if (selector === "main p") replacement.selectNodeContents(proof.parent);
                        else {
                            const node = selector === "shortened" ? proof.text : document.querySelector(selector).firstChild;
                            replacement.setStart(node, 0);
                            replacement.setEnd(node, selector === "shortened" ? 63 : 64);
                        }
                        selection.removeAllRanges(); selection.addRange(replacement);
                        return true;
                        """, ["selector": selector]) as? Bool, true)
                    XCTAssertNil(try fixture.proof("audit"), "\(fixture.label) selector=\(selector)")
                    _ = try fixture.call("const s = getSelection(); s.removeAllRanges(); s.addRange(window.__md2TestCopy.range); return true;", [:])
                    XCTAssertEqual(try fixture.proof("audit"), proof)
                }
                let overrideStyle = """
                    const target = window.__md2TestCopy.target;
                    window.__restoreHostedStyle = window.getComputedStyle;
                    window.getComputedStyle = function (...args) {
                        const style = window.__restoreHostedStyle(...args);
                        if (args[0] !== target) return style;
                        return new Proxy(style, {get(object, key) {
                            if (key === property) return value;
                            const original = Reflect.get(object, key, object);
                            return typeof original === 'function' ? original.bind(object) : original;
                        }});
                    };
                    return true;
                    """
                for (property, value, allowed) in [
                    ("fontFamily", "'SF Mono', 'Menlo', Consolas, monospace", true),
                    ("fontFamily", "Menlo, SF Mono, Consolas, monospace", false), ("fontSize", "15px", false)
                ] {
                    _ = try fixture.call(overrideStyle, ["property": property, "value": value])
                    XCTAssertEqual(try fixture.proof("audit") != nil, allowed, property)
                    _ = try fixture.call("window.getComputedStyle = window.__restoreHostedStyle; return true;", [:])
                }
                _ = try fixture.call("""
                    const original = Range.prototype.getClientRects, text = window.__md2TestCopy.text;
                    Range.prototype.getClientRects = function () {
                        const rects = original.call(this);
                        return this.startContainer === text && this.startOffset === 0 && this.endOffset === 64
                            ? [rects[0], rects[0]] : rects;
                    };
                    window.__restoreHostedRects = () => { Range.prototype.getClientRects = original; };
                    return true;
                    """, [:])
                XCTAssertNil(try fixture.proof("audit"))
                _ = try fixture.call("window.__restoreHostedRects(); return true;", [:])
                XCTAssertEqual(try fixture.proof("audit"), proof)
                if order == "gj" {
                    try fixture.swapBlocks()
                    try fixture.swapBlocks()
                } else {
                    _ = try fixture.call("""
                        const saved = window.__md2TestCopy, same = saved.text.cloneNode();
                        saved.text.replaceWith(same);
                        saved.range.setStart(same, 0); saved.range.setEnd(same, 64);
                        const selection = getSelection(); selection.removeAllRanges(); selection.addRange(saved.range);
                        return true;
                        """, [:])
                }
                XCTAssertNil(try fixture.proof("check"), "\(fixture.label) hosted code rejected replacement")
            }
        }
    }

    func testFragmentationEvidenceCannotFollowAnOverrideOrAReferenceSwap() throws {
        let page = URL(string: "md2-doc://document/AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA/index.html")!
        try checkInlineFragmentationOverride(page)
        let cases: [(String, String)] = [
            ("source", """
                const owner = document.querySelector("head>style"), previous = owner.textContent;
                owner.textContent += "html{widows:" + current + " !important}";
                const changed = owner.textContent !== previous;
                owner.textContent = previous;
                return changed;
                """),
            ("ruleWrite", """
                const rule = Array.from(document.styleSheets[1].cssRules).find(rule => rule.selectorText === ":root");
                const before = rule.style.cssText;
                rule.style.setProperty("widows", "1", "important");
                const changed = rule.style.getPropertyValue("widows") === "1";
                rule.style.cssText = before;
                return changed && rule.style.cssText === before;
                """),
            ("ruleProperty", """
                const rule = Array.from(document.styleSheets[1].cssRules).find(rule => rule.selectorText === ":root");
                const before = rule.style.cssText;
                rule.style.orphans = "1";
                const changed = rule.style.getPropertyValue("orphans") === "1";
                rule.style.cssText = before;
                return changed && rule.style.cssText === before;
                """),
            ("insertRule", """
                const sheet = document.styleSheets[1], before = sheet.cssRules.length;
                const position = sheet.insertRule("html{orphans:" + current + "}", before);
                const inserted = sheet.cssRules.length === before + 1;
                sheet.deleteRule(position);
                return inserted && sheet.cssRules.length === before;
                """),
            ("adoptedSheet", """
                const sheet = new CSSStyleSheet();
                sheet.replaceSync("html{orphans:" + current + "}");
                document.adoptedStyleSheets.push(sheet);
                const added = document.adoptedStyleSheets.length === 1;
                document.adoptedStyleSheets.pop();
                return added && document.adoptedStyleSheets.length === 0;
                """),
            ("disabledOwner", """
                const owner = document.querySelector("head>style");
                owner.disabled = true;
                const disabled = owner.sheet.disabled;
                owner.disabled = false;
                return disabled && !owner.sheet.disabled;
                """)
        ]
        for (name, mutation) in cases {
            let fixture = try StyleOrderSyntheticPage(.bare, .light, order: "gj", page: page)
            let pin = try XCTUnwrap(fixture.proof("pin"), name)
            let current = fixture.validation.reference == .auto ? "auto" : "2"
            XCTAssertTrue(try fixture.call(mutation, ["current": current]) as? Bool == true, name)
            XCTAssertTrue(try fixture.proof("audit") == pin, name)
            XCTAssertTrue(try fixture.proof("check") == nil, name)
            XCTAssertTrue(try fixture.proof("pin") == nil, name)
        }
        let fixture = try StyleOrderSyntheticPage(.bare, .light, order: "gj", page: page)
        let pin = try XCTUnwrap(fixture.proof("pin"))
        let alternate = fixture.validation.reference == .auto ? "two" : "auto"
        let wrong = fixture.arguments.merging(["binding": "check", "fixtureReference": alternate]) { _, next in next }
        XCTAssertTrue(try fixture.call(PreviewCopyDOM.probe, wrong) is NSNull)
        XCTAssertTrue(try fixture.proof("audit") == pin)
        XCTAssertTrue(try fixture.proof("check") == nil)
        XCTAssertTrue(try fixture.proof("pin") == nil)

        let unpinned = try StyleOrderSyntheticPage(.bare, .light, order: "gj", page: page)
        let initial = unpinned.validation.reference == .auto ? "auto" : "2"
        XCTAssertTrue(try unpinned.call("""
            const node = document.querySelector("main");
            // Retain raw authorship even if this engine drops the value in CSSOM.
            node.setAttribute("style", "orphans: " + initial + " !important");
            return getComputedStyle(node).orphans === initial;
            """, ["initial": initial]) as? Bool == true)
        XCTAssertTrue(try unpinned.proof("pin") == nil)
        print("MD2_OFFSCREEN_OBSERVATION model=\(fixture.validation.reference.rawValue) nonInlineCases=\(cases.count + 1) sameValueCheck=1")
    }

    private func checkInlineFragmentationOverride(_ page: URL) throws {
        for path in ["cssom", "authored", "discardedCSSOM", "discarded"] {
            let fixture = try StyleOrderSyntheticPage(.bare, .light, order: "gj", page: page)
            let pin = try XCTUnwrap(fixture.proof("pin"), path)
            XCTAssertTrue(try fixture.proof("check") == pin, path)
            let current = fixture.validation.reference == .auto ? "auto" : "2"
            let evidence = try XCTUnwrap(try fixture.call("""
                const node = document.querySelector("main"), scratch = document.createElement("main");
                const baseline = node.getAttribute("style");
                const before = getComputedStyle(node).orphans;
                const useCSSOM = path === "cssom" || path === "discardedCSSOM";
                const value = path.startsWith("discarded") ? "md2-invalid-fragment" : current;
                const authored = "orphans: " + value + " !important";
                const write = element => {
                    if (useCSSOM) element.style.setProperty("orphans", value, "important");
                    else element.setAttribute("style", authored);
                };
                write(scratch);
                const retained = scratch.style.getPropertyValue("orphans") === value &&
                    scratch.style.getPropertyPriority("orphans") === "important";
                const dropped = scratch.style.getPropertyValue("orphans") === "" &&
                    scratch.style.getPropertyPriority("orphans") === "";
                const observer = new MutationObserver(() => {});
                observer.observe(node, {attributes: true, attributeOldValue: true, attributeFilter: ["style"]});
                write(node);
                const written = node.getAttribute("style");
                const matchesScratch = written === scratch.getAttribute("style") &&
                    node.style.getPropertyValue("orphans") === scratch.style.getPropertyValue("orphans") &&
                    node.style.getPropertyPriority("orphans") === scratch.style.getPropertyPriority("orphans");
                const sameComputed = getComputedStyle(node).orphans === current;
                if (written !== baseline) {
                    if (baseline === null) node.removeAttribute("style"); else node.setAttribute("style", baseline);
                }
                const records = observer.takeRecords();
                observer.disconnect();
                return {
                    precise: baseline === null && before === current && sameComputed && matchesScratch &&
                        retained !== dropped && node.getAttribute("style") === baseline &&
                        (written === baseline ? records.length === 0 :
                         records.length === 2 && records[0].oldValue === baseline && records[1].oldValue === written),
                    retained, dropped, changed: written !== baseline,
                    rawAuthored: written === authored
                };
                """, ["current": current, "path": path]) as? [String: Bool], path)
            _ = try XCTUnwrap(evidence["precise"] == true ? true : nil, path)
            let changed = try XCTUnwrap(evidence["changed"], path)
            let retained = try XCTUnwrap(evidence["retained"], path)
            if path == "cssom" || path == "discardedCSSOM" {
                if retained { XCTAssertTrue(changed, path) }
            } else {
                XCTAssertTrue(changed && evidence["rawAuthored"] == true, path)
            }
            if path.hasPrefix("discarded") { XCTAssertTrue(evidence["dropped"] == true, path) }
            // Audit sees the restored DOM. The first bound check must still
            // reject a recorded mutation, and must still accept a CSSOM no-op.
            XCTAssertTrue(try fixture.proof("audit") == pin, path)
            let checked = try fixture.proof("check")
            XCTAssertTrue(changed ? checked == nil : checked == pin, path)
            XCTAssertTrue(try fixture.proof("pin") == nil, path)
            print("MD2_OFFSCREEN_INLINE model=\(fixture.validation.reference.rawValue) path=\(path) "
                + "retained=\(retained) mutated=\(changed) boundRejected=\(checked == nil)")
        }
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
                length: 85, width: 420, height: 650,
                selectionRects: [{...rect(0), right: rect(39).right}, {...rect(40), right: rect(84).right}],
                characterRects: i => [rect(i)], sameRange: () => true
            };
            const run = changes => checkGeometry({...valid, ...changes}).condition;
            const replace = (index, rects) => i => i === index ? rects : [rect(i)];
            const marker = (adjacent, edge) => ({...adjacent, left: adjacent[edge], right: adjacent[edge], width: 0});
            const before = marker(rect(39), "right"), after = marker(rect(40), "left");
            const withBoundary = (i, rects) => {
                const result = checkGeometry({...valid, characterRects: replace(i, rects)});
                return result.condition + ":" + result.normalizedBoundaries;
            };
            const offEdge = {...before, left: 1, right: 1};
            const wrongEdge = checkGeometry({...valid, characterRects: replace(40, [rect(40), offEdge]),
                caretRects: i => i === 40 ? [before, after] : [after],
                textSliceRects: (start, end) => start === 0 && end === 40
                    ? [{...rect(0), right: offEdge.left, width: offEdge.left}] : [rect(40)]});
            const wrongNeighbors = checkGeometry({...valid, characterRects: i => {
                if (i === 40) return [rect(40), offEdge];
                if (i === 41) return [rect(41), rect(41)];
                return [rect(i)];
            }});
            return {
                valid: run({}),
                rectCount: run({characterRects: replace(4, [rect(4), rect(4)])}),
                previousLineBoundary: withBoundary(40, [before, rect(40)]),
                nextLineBoundary: withBoundary(39, [rect(39), after]),
                sameLineMarker: run({characterRects: replace(4, [rect(4), marker(rect(3), "right")])}),
                misplacedMarker: wrongEdge.condition,
                wrongEdgeEvidence: wrongEdge.previousBoundary,
                wrongEdgeOffsets: wrongEdge.previousBoundaryOffsets,
                wrongCaretOffsets: wrongEdge.markerOffsets,
                wrongSliceEdges: wrongEdge.textSliceEdges,
                duplicateNeighborEvidence: wrongNeighbors.nextBoundary,
                invisibleMarker: run({characterRects: replace(40, [rect(40), {...before, left: 421, right: 421}])}),
                noEffectiveRect: run({characterRects: replace(40, [before, after])}),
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
            "previousLineBoundary": "ok:1", "nextLineBoundary": "ok:1",
            "sameLineMarker": "characterRectCount", "misplacedMarker": "characterRectCount",
            "wrongEdgeEvidence": "line:1,top:1,bottom:1,characterEdge:0,rowBounds:1,selectionEdge:0",
            "wrongEdgeOffsets": "character:-79,selectionLeft:1,selectionRight:-79",
            "wrongCaretOffsets": "start:2:-79,end:1:",
            "wrongSliceEdges": "prefixEnd:1:0,suffixStart:0:",
            "duplicateNeighborEvidence": "neighborCount:2,effective:2",
            "invisibleMarker": "characterRectCount", "noEffectiveRect": "characterRectCount",
            "visibility": "characterVisibility", "lineOrder": "characterLineOrder",
            "horizontalOrder": "characterHorizontalOrder", "length": "textLength",
            "firstLine": "firstSelectionLine", "lastLine": "lastSelectionLine",
            "endpointOrder": "endpointLineOrder", "identity": "rangeIdentity"
        ]
        XCTAssertEqual(result, expected)
        let fractional = try fixture.call(Self.geometryCheck + "\n" + Self.boundaryEvidence + "\n" + """
            const rect = (left, right, top) => ({left, right, top, bottom: top + 10, width: right - left, height: 10});
            const test = (shift, direction, markerDelta = 0, characterDelta = 0, selectionDelta = 0,
                          reverse = false) => {
                const char = i => {
                    const row = i < 40 ? 0 : 40;
                    const start = 0.375 + shift + 2 * (i - row);
                    return rect(start + (direction === "next" && i === 40 ? characterDelta : 0),
                        start + 2 + (direction === "previous" && i === 39 ? characterDelta : 0), row ? 12 : 0);
                };
                const previous = direction === "previous", i = previous ? 40 : 39;
                const edge = (previous ? 80.375 : 0.375) + shift + markerDelta;
                const m = rect(edge, edge, previous ? 0 : 12);
                const characters = j => j < 0 || j >= 85 ? [] : j !== i ? [char(j)]
                    : reverse ? [char(j), m] : [m, char(j)];
                const rows = [rect(0.375 + shift, 80.375 + shift + (previous ? selectionDelta : 0), 0),
                    rect(0.375 + shift + (previous ? 0 : selectionDelta), 90.375 + shift, 12)];
                const measured = checkGeometry({length: 85, width: 420, height: 650, selectionRects: rows,
                    characterRects: characters, sameRange: () => true,
                    caretRects: () => [m], textSliceRects: () => [rect(edge, edge + 2, m.top)]});
                return {measured, boundary: markerBoundary(i, characters, 420, 650)};
            };
            const accepted = ["previous", "next"].flatMap(side => [0, 0.5].flatMap(shift =>
                [false, true].map(reverse => test(shift, side, 0, 0, 0, reverse))));
            const rejected = ["previous", "next"].flatMap(side => [-1/64, 1/64].flatMap(delta => [
                test(0, side, delta), test(0, side, 0, delta), test(0, side, 0, 0, delta)
            ]));
            rejected.push(test(0, "previous", -0.375, 1/64, -1/64));
            const marker = rect(80.375, 80.375, 0), first = rect(0.375, 2.375, 12);
            const evidence = earlierMarker => boundaryRanges(40, 85, (start, end) => {
                if (start === 40 && end === 85) return earlierMarker ? [marker, first] : [first];
                if (start === 40 && end === 40) return earlierMarker ? [rect(0.375, 0.375, 12)] : [];
                return [];
            });
            const a = evidence(true), b = evidence(false);
            return {
                accepted: accepted.every(x => x.measured.condition === "ok" && x.measured.normalizedBoundaries === "1"),
                rejected: rejected.every(x => x.measured.condition === "characterRectCount"),
                directions: accepted.map(x => x.boundary?.side + ":" + x.boundary?.b).join(","),
                exactFaults: rejected.slice(0, 3).map(x => x.measured.previousBoundary).join(";"),
                suffixAndCaret: a.suffix.length === 2 && a.suffix[0][4] === 0 && b.suffix.length === 1
                    && a.caret.length === 1 && a.caret[0][2] === 12 && b.caret.length === 0
            };
            """, [:]) as? [String: Any]
        XCTAssertEqual(fractional?["accepted"] as? Bool, true)
        XCTAssertEqual(fractional?["rejected"] as? Bool, true)
        XCTAssertEqual(fractional?["directions"] as? String,
                       Array(repeating: "previous:40", count: 4).joined(separator: ",") + ","
                       + Array(repeating: "next:40", count: 4).joined(separator: ","))
        XCTAssertEqual(fractional?["exactFaults"] as? String, [
            "line:1,top:1,bottom:1,characterEdge:0,rowBounds:1,selectionEdge:0",
            "line:1,top:1,bottom:1,characterEdge:0,rowBounds:1,selectionEdge:1",
            "line:1,top:1,bottom:1,characterEdge:1,rowBounds:1,selectionEdge:0"
        ].joined(separator: ";"))
        XCTAssertEqual(fractional?["suffixAndCaret"] as? Bool, true)

        let lineStarts = try fixture.call(Self.geometryCheck + "\n" + """
            const keys = ["left", "right", "top", "bottom", "width", "height"];
            const rect = (left, right, top) => [left, right, top, top + 10, right - left, 10];
            const caret = r => rect(r[0], r[0], r[2]);
            const fixture = (b, x) => {
                const chars = Array.from({length: 85}, (_, i) => {
                    const left = x + 2 * (i < b ? i : i - b);
                    return [rect(left, left + 2, i < b ? 3 : 17)];
                });
                const [left] = chars[b - 1], [right] = chars[b], [following] = chars[b + 1], [last] = chars.at(-1);
                const markerX = left[1] - 0.5;
                const marker = rect(markerX, markerX, left[2]);
                const prefix = rect(x, left[1] + 0.125, left[2]), suffix = rect(x, last[1] + 0.125, right[2]);
                chars[b] = [marker, right];
                return {stable: true, hasRange: true, boundary: {b, side: "previous"},
                    selection: [prefix, suffix], fullText: [prefix, suffix], chars, ranges: {
                        left: [left], right: [marker, right], crossing: [left, right], prefix: [prefix],
                        suffix: [marker, suffix], suffixAfter: [rect(following[0], last[1], right[2])],
                        caretBefore: [caret(left)], caret: [caret(right)], caretAfter: [caret(following)]
                    }};
            };
            const run = info => {
                const objects = values => (values ?? []).map(r => Object.fromEntries(keys.map((key, i) => [key, r[i]])));
                const {b} = info.boundary ?? {};
                return checkGeometry({length: info.chars.length, selectionRects: objects(info.selection),
                    characterRects: i => objects(info.chars[i]), width: 420, height: 650,
                    sameRange: () => info.hasRange, lineStart: info});
            };
            const result = {}, record = (name, info) => {
                const measured = run(info);
                result[name] = measured.condition === "ok" ? "ok:" + measured.checkedLineStarts : measured.condition;
            };
            const example = () => fixture(29, 5.375);
            record("earlierBreak", example());
            record("laterBreak", fixture(51, 7.625));
            for (const key of Object.keys(example().ranges)) {
                const missing = example();
                delete missing.ranges[key];
                record("missing-" + key, missing);
                const displaced = example(), r = [...displaced.ranges[key][0]];
                r[0] += 1/64; r[1] += 1/64;
                displaced.ranges[key][0] = r;
                record("displaced-" + key, displaced);
            }
            const invalid = {
                unstable: e => { e.stable = false; },
                differentRange: e => { e.hasRange = false; },
                noBoundary: e => { delete e.boundary; },
                offByOne: e => { e.boundary.b++; },
                wrongSide: e => { e.boundary.side = "next"; },
                duplicateNeighbor: e => { e.chars[28] = [...e.chars[28], ...e.chars[28]]; },
                duplicateRow: e => { e.selection = [e.selection[0], ...e.selection]; },
                fullTextDrift: e => { e.fullText = e.fullText.slice(1); },
                wrongMarkerRow: e => { e.chars[29][0] = caret(e.chars[29][1]); },
                markerOutsideLastGlyph: e => {
                    const mark = rect(e.chars[28][0][0] - 1, e.chars[28][0][0] - 1, e.chars[28][0][2]);
                    e.chars[29][0] = mark; e.ranges.right[0] = mark; e.ranges.suffix[0] = mark;
                },
                crossingIncludesMarker: e => { e.ranges.crossing = [e.chars[29][0], ...e.ranges.crossing]; },
                suffixOmitsMarker: e => { e.ranges.suffix = e.ranges.suffix.slice(1); },
                suffixAfterRetainsMarker: e => { e.ranges.suffixAfter = [...e.ranges.suffix]; },
                foldedOnPreviousRow: e => { e.ranges.caret = [...e.ranges.caretBefore]; }
            };
            for (const [name, damage] of Object.entries(invalid)) {
                const info = example();
                damage(info);
                record(name, info);
            }
            return result;
            """, [:]) as? [String: String]
        var expectedStarts = ["earlierBreak": "ok:1", "laterBreak": "ok:1"]
        for key in ["left", "right", "crossing", "prefix", "suffix", "suffixAfter", "caretBefore", "caret", "caretAfter"] {
            expectedStarts["missing-\(key)"] = "characterRectCount"
            expectedStarts["displaced-\(key)"] = "characterRectCount"
        }
        for key in ["unstable", "differentRange", "noBoundary", "offByOne", "wrongSide", "duplicateNeighbor",
                    "duplicateRow", "fullTextDrift", "wrongMarkerRow", "markerOutsideLastGlyph", "crossingIncludesMarker",
                    "suffixOmitsMarker", "suffixAfterRetainsMarker", "foldedOnPreviousRow"] {
            expectedStarts[key] = "characterRectCount"
        }
        XCTAssertEqual(lineStarts, expectedStarts)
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

    func testIndependentFixedFixtureObservationsSurviveAnEarlierProofRejection() throws {
        var cases = 0
        for theme in DedicatedContentPlan.Theme.allCases {
            for order in ["gj", "jg"] {
                let page = URL(string: "md2-doc://document/\(UUID().uuidString)/index.html")!
                let code = try StyleOrderSyntheticPage(.code, theme, order: order, page: page)
                let codeProof = try code.inspection("audit")
                let font = try XCTUnwrap(code.call(PreviewCopyDOM.fixtureSerialization + "\n" + """
                    return codeFamilyShape(getComputedStyle(window.__md2TestCopy.target).fontFamily);
                    """, [:]) as? String)
                if let rejection = codeProof.rejection {
                    print("MD2_OFFSCREEN_OBSERVATION \(code.label) \(rejection) fontFamily=\(font)")
                }
                let link = try StyleOrderSyntheticPage(.link, theme, order: order, page: page)
                let linkProof = try link.inspection("audit")
                let geometry = try XCTUnwrap(measureAutolink(link))
                if let rejection = linkProof.rejection {
                    print("MD2_OFFSCREEN_OBSERVATION \(link.label) \(rejection) geometry \(Self.boundaryDetail(geometry))")
                }
                // This test checks observation delivery. The original tests still
                // assert the proof, the relevant geometry, and all rejections.
                cases += 2
            }
        }
        XCTAssertEqual(cases, 8)
        print("MD2_OFFSCREEN_OBSERVATION sampled=\(cases)")
    }
}
