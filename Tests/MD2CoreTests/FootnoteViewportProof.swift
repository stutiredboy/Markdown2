import Foundation

struct FootnoteViewportProof: Decodable, Equatable {
    struct VisualViewport: Decodable, Equatable {
        var width, height, scale, offsetLeft, offsetTop, pageLeft, pageTop: Double
    }

    var standardsMode, rootScrolls, verticalScrollAllowed, untransformed: Bool
    var innerWidth, innerHeight, clientWidth, clientHeight, scrollWidth, scrollHeight: Int
    var scrollX, scrollY, rootScrollY: Double
    var visual: VisualViewport?
    var boxes: [[Double]]

    static let snapshot = """
        (() => {
            const root = document.documentElement, body = document.body;
            const rootStyle = getComputedStyle(root), bodyStyle = getComputedStyle(body);
            const viewport = visualViewport;
            const overflowY = rootStyle.overflowX === 'visible' && rootStyle.overflowY === 'visible'
                ? bodyStyle.overflowY : rootStyle.overflowY;
            const elements = [root, body, document.querySelector('main'), document.querySelector('sup.footnote-ref a')];
            const untransformed = elements.every(element => {
                if (!element) return false;
                const style = getComputedStyle(element);
                return style.transform === 'none' && (style.zoom === '1' || style.zoom === 'normal');
            });
            return {
                standardsMode: document.compatMode === 'CSS1Compat', rootScrolls: document.scrollingElement === root,
                verticalScrollAllowed: ['visible', 'auto', 'scroll'].includes(overflowY), untransformed,
                innerWidth, innerHeight, clientWidth: root.clientWidth, clientHeight: root.clientHeight,
                scrollWidth: root.scrollWidth, scrollHeight: root.scrollHeight, scrollX, scrollY, rootScrollY: root.scrollTop,
                visual: viewport ? {width: viewport.width, height: viewport.height, scale: viewport.scale,
                    offsetLeft: viewport.offsetLeft, offsetTop: viewport.offsetTop,
                    pageLeft: viewport.pageLeft, pageTop: viewport.pageTop} : null,
                boxes: elements.map(element => {
                    if (!element) return [];
                    const box = element.getBoundingClientRect();
                    return [box.left + scrollX, box.top + scrollY, box.width, box.height];
                })
            };
        })()
        """

    static func decode(_ value: Any?) throws -> Self? {
        guard let value, JSONSerialization.isValidJSONObject(value) else { return nil }
        return try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: value))
    }

    func failures(after: Self, tooltipEdges: [Double]?, pageZoom: Double) -> [String] {
        func scrollable(_ sample: Self) -> Bool {
            sample.verticalScrollAllowed && sample.scrollHeight > sample.clientHeight && sample.rootScrollY == sample.scrollY
        }
        func usableWidth(_ sample: Self) -> Bool {
            guard sample.boxes.count == 4, sample.boxes.allSatisfy({
                $0.count == 4 && $0.allSatisfy(\.isFinite) && $0[2] > 0 && $0[3] > 0
            }) else { return false }
            // Root layout supplies a second measurement of the space inside
            // the vertical slot. Overlay scrollers leave that slot at zero.
            return sample.clientWidth > 0 && sample.clientHeight > 0 && sample.innerWidth >= sample.clientWidth
                && sample.innerHeight == sample.clientHeight && sample.boxes[0][0] == 0
                && sample.boxes[0][2] == Double(sample.clientWidth)
        }
        func viewportMatches(_ sample: Self) -> Bool {
            guard let visual = sample.visual else { return false }
            return visual.width == Double(sample.clientWidth) && visual.height == Double(sample.clientHeight)
                && visual.scale == 1 && visual.offsetLeft == 0 && visual.offsetTop == 0
                && visual.pageLeft == 0 && visual.pageTop == sample.scrollY && sample.scrollX == 0
        }
        let boundsFit: Bool
        if let edges = tooltipEdges, edges.count == 4, edges.allSatisfy(\.isFinite) {
            let left = edges[0], top = edges[1], right = edges[2], bottom = edges[3]
            boundsFit = left >= 10 && right <= Double(after.clientWidth) - 10
                && bottom <= Double(after.clientHeight) - 10 && left < right && top < bottom
        } else {
            boundsFit = false
        }
        return [
            ("root", standardsMode && rootScrolls && after.standardsMode && after.rootScrolls),
            ("usableWidth", usableWidth(self) && usableWidth(after)),
            ("verticalScroll", scrollable(self) && scrollable(after)),
            ("viewport", pageZoom == 1 && untransformed && after.untransformed && viewportMatches(self) && viewportMatches(after)),
            ("horizontalOverflow", scrollWidth == clientWidth && after.scrollWidth == after.clientWidth),
            ("tooltipBounds", boundsFit),
            ("layout", self == after)
        ].compactMap { $0.1 ? nil : $0.0 }
    }
}
