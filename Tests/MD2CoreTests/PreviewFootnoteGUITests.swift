import AppKit
import MD2Core
import SwiftUI
import WebKit
import XCTest
@testable import MD2App

enum FootnoteTextObservation {
    static func difference(before: String?, after: String?) -> String {
        guard let before, let after else { return "category=missing" }
        let first = zip(before.utf16, after.utf16).prefix { $0.0 == $0.1 }.count
        let delta = after.utf16.count - before.utf16.count
        let category: String
        if before == after {
            category = "equal"
        } else if before.unicodeScalars.filter({ !CharacterSet.newlines.contains($0) })
                    == after.unicodeScalars.filter({ !CharacterSet.newlines.contains($0) }) {
            category = "newline"
        } else if before.unicodeScalars.filter({ !CharacterSet.whitespacesAndNewlines.contains($0) })
                    == after.unicodeScalars.filter({ !CharacterSet.whitespacesAndNewlines.contains($0) }) {
            category = "whitespace"
        } else {
            category = "content"
        }
        return "category=\(category) firstUTF16=\(first) lengthDelta=\(delta)"
    }
}

final class PreviewFootnoteGUITests: XCTestCase {
    private let tip = "document.querySelector('body > .md2-footnote-tooltip')"
    private let ref = "document.querySelector('sup.footnote-ref a')"

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1",
                          "Requires a native WebKit preview.")
    }

    @MainActor
    func testHoverReadsRepeatedNoteWithoutMovingOrDuplicatingItAndClickStillNavigates() throws {
        let h = InteractionTestWindow()
        defer { h.close() }
        let source = "正文[^note] 再次引用[^note]\n\n" + String(repeating: "paragraph\n\n", count: 40)
            + "[^note]: **说明** [链接](https://example.com) `<img src=x>`\n    第二行"
        let web = try mount(source, h)
        let second = "document.querySelectorAll('sup.footnote-ref a')[1]"
        let point = try midpoint(second, web, h)
        let before = try h.js("""
            (() => {
                const main = document.querySelector('main');
                window.__md2FootnoteDiagnostic = {
                    body: document.body.textContent, main: main?.innerText, mainText: main?.textContent,
                    blocks: Array.from(main?.children ?? [], node => {
                        const text = node.innerText, box = node.getBoundingClientRect();
                        return [node, text, box.top, box.width, box.height];
                    }),
                    definitions: [...document.querySelectorAll('section.footnotes li')]
                };
                return document.body.innerText;
            })()
            """, web) as? String
        try h.dragMouse(to: point, in: web)
        try h.waitForPage("!!\(tip)", in: web, context: "native hover on the second reference")
        XCTAssertTrue(try h.js("\(tip).getAttribute('aria-label')", web) as? String == "说明 链接 <img src=x> 第二行",
                      "Repeated reference exposes the exact label")
        XCTAssertEqual(try h.js("\(tip).childNodes.length", web) as? Int, 0)
        let after = try h.js("""
            (() => {
                const previous = window.__md2FootnoteDiagnostic;
                const main = document.querySelector('main');
                const blocks = Array.from(main?.children ?? []);
                const definitions = [...document.querySelectorAll('section.footnotes li')];
                const sameBlocks = blocks.length === previous.blocks.length &&
                    blocks.every((node, i) => node === previous.blocks[i][0]);
                const firstBlockDiff = sameBlocks
                    ? blocks.findIndex((node, i) => node.innerText !== previous.blocks[i][1]) : -1;
                const beforeBlock = previous.blocks[firstBlockDiff]?.[1];
                const changedBlock = blocks[firstBlockDiff], afterBlock = changedBlock?.innerText;
                const box = changedBlock?.getBoundingClientRect(), previousBlock = previous.blocks[firstBlockDiff];
                return {body: document.body.innerText,
                    rawBodyMatches: document.body.textContent === previous.body,
                    mainMatches: main?.innerText === previous.main,
                    rawMainMatches: main?.textContent === previous.mainText,
                    sameBlocks, firstBlockDiff,
                    blockIsFootnotes: changedBlock?.matches('section.footnotes') === true,
                    blockLayoutMatches: !!box && box.top === previousBlock[2]
                        && box.width === previousBlock[3] && box.height === previousBlock[4],
                    blockHasNewTrailingBreak: typeof beforeBlock === 'string' &&
                        !beforeBlock.endsWith('\\n') && afterBlock?.endsWith('\\n') === true,
                    tooltipOutsideMain: main?.contains(\(tip)) === false,
                    blockLengthDelta: typeof beforeBlock === 'string' && typeof afterBlock === 'string'
                        ? afterBlock.length - beforeBlock.length : 0,
                    definitionsMatch: definitions.length === previous.definitions.length &&
                        definitions.every((node, i) => node === previous.definitions[i]),
                    definitionCount: definitions.length};
            })()
            """, web) as? [String: Any]
        let visibleBody = after?["body"] as? String
        let comparison = ["rawBodyMatches", "mainMatches", "rawMainMatches", "sameBlocks", "definitionsMatch",
                          "blockIsFootnotes", "blockLayoutMatches", "blockHasNewTrailingBreak", "tooltipOutsideMain"].map { key in
            "\(key)=\((after?[key] as? Bool).map(String.init) ?? "unavailable")"
        }.joined(separator: " ")
        XCTAssertTrue(before?.isEmpty == false && visibleBody == before,
                      "MD2_FOOTNOTE_TEXT \(FootnoteTextObservation.difference(before: before, after: visibleBody)) "
                      + "\(comparison) definitionCount=\(after?["definitionCount"] as? Int ?? 0) "
                      + "firstBlockDiff=\(after?["firstBlockDiff"] as? Int ?? -1) "
                      + "blockLengthDelta=\(after?["blockLengthDelta"] as? Int ?? 0)")
        for key in ["rawBodyMatches", "mainMatches", "rawMainMatches", "sameBlocks", "definitionsMatch", "tooltipOutsideMain"] {
            XCTAssertEqual(after?[key] as? Bool, true, key)
        }
        XCTAssertEqual(try h.js("scrollY", web) as? Double, 0)
        XCTAssertEqual(try h.js("document.elementFromPoint(\(point.x), \(point.y)) === \(second)", web) as? Bool, true)

        try capture("footnote-bilingual", web)
        try h.dragMouse(to: NSPoint(x: 15, y: 15), in: web)
        try h.waitForPage("!\(tip)", in: web, context: "pointer leaves the reference")
        XCTAssertEqual(try h.js("document.body.innerText", web) as? String, before)
        XCTAssertEqual(try h.js("document.querySelector('main').innerText === window.__md2FootnoteDiagnostic.main", web) as? Bool, true)
        try h.dragMouse(to: point, in: web)
        try h.waitForPage("!!\(tip)", in: web, context: "reopened on hover")
        XCTAssertEqual(try h.js("document.body.innerText", web) as? String, before)
        XCTAssertEqual(try h.js("document.querySelector('main').innerText === window.__md2FootnoteDiagnostic.main", web) as? Bool, true)
        try h.click(at: point, in: web)
        try h.waitForPage("!\(tip) && scrollY > 500 && document.getElementById('fn-note').getBoundingClientRect().top < innerHeight",
                          in: web, context: "click still follows the definition link")
    }

    @MainActor
    func testFocusedTooltipFitsNarrowViewportAndEscapeKeepsFocusInBothAppearances() throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let h = InteractionTestWindow()
            defer { h.close() }
            h.window.appearance = NSAppearance(named: appearance)
            let web = try mount("See[^x]\n\n[^x]: " + String(repeating: "abcdef", count: 500), h)
            XCTAssertTrue(h.window.makeFirstResponder(web))
            let before = try FootnoteViewportProof.decode(h.js("""
                (() => {
                    const before = \(FootnoteViewportProof.snapshot);
                    \(ref).focus();
                    return before;
                })()
                """, web))
            try h.waitForPage("!!\(tip) && \(ref).getAttribute('aria-describedby') === \(tip).id",
                              in: web, context: "focused footnote is described by its tooltip")
            let valid = try h.js("""
                (() => {
                    const tip = \(tip), rect = tip.getBoundingClientRect(), style = getComputedStyle(tip);
                    return {
                        leftInset: rect.left >= 10, rightInset: rect.right <= innerWidth - 10,
                        bottomInset: rect.bottom <= innerHeight - 10,
                        belowReference: rect.top > \(ref).getBoundingClientRect().bottom,
                        minimumHeight: rect.height >= 45,
                        textColor: style.color === getComputedStyle(document.body).color,
                        backgroundColor: style.backgroundColor === getComputedStyle(document.body).backgroundColor,
                        ellipsis: tip.getAttribute('aria-label').endsWith('…'),
                        viewport: \(FootnoteViewportProof.snapshot),
                        tooltipEdges: [rect.left, rect.top, rect.right, rect.bottom]
                    };
                })()
                """, web) as? [String: Any]
            let fields = ["leftInset", "rightInset", "bottomInset", "belowReference", "minimumHeight",
                          "textColor", "backgroundColor", "ellipsis"]
            let missing = fields.filter { valid?[$0] as? Bool != true }
            let after = try FootnoteViewportProof.decode(valid?["viewport"])
            let widthFailures: [String]
            if let before, let after {
                widthFailures = before.failures(after: after, tooltipEdges: valid?["tooltipEdges"] as? [Double],
                                                pageZoom: Double(web.pageZoom))
            } else {
                widthFailures = ["viewportUnavailable"]
            }
            let deltas = after.map { sample in
                "innerMinusClient=\(sample.innerWidth - sample.clientWidth) scrollMinusClient=\(sample.scrollWidth - sample.clientWidth)"
            } ?? "viewportDeltas=unavailable"
            let theme = appearance == .aqua ? "light" : "dark"
            XCTAssertTrue(missing.isEmpty && widthFailures.isEmpty,
                          "MD2_FOOTNOTE_LAYOUT theme=\(theme) failed=\((missing + widthFailures).joined(separator: ",")) \(deltas)")
            try capture("footnote-\(appearance.rawValue)", web)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: h.window.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            web.keyDown(with: event)
            try h.waitForPage("!\(tip) && document.activeElement === \(ref) && !\(ref).hasAttribute('aria-describedby')",
                              in: web, context: "Escape leaves the reference focused")
        }
    }

    @MainActor
    func testNearBottomAppearsAboveLinkAndScrollDismissesIt() throws {
        let h = InteractionTestWindow()
        let clock = ContinuousClock()
        let started = clock.now
        var sequence = 0
        var phase = "mount"
        var moves = 0
        var observation: BottomFootnoteObserver?
        func log(_ kind: String, _ detail: String) {
            sequence += 1
            let line = "\(kind) seq=\(sequence) phase=\(phase) elapsed=\(started.duration(to: clock.now)) moves=\(moves) \(detail)\n"
            FileHandle.standardError.write(Data(line.utf8))
        }
        defer {
            log("MD2_FOOTNOTE_CLEANUP", "stopWillSend=\(observation != nil)")
            observation?.stop()
            log("MD2_FOOTNOTE_CLEANUP", "stopSent=\(observation != nil) orderOutAndDrain=begin")
            h.close(retainMountedPreview: true)
            log("MD2_FOOTNOTE_CLEANUP", "orderOutAndDrain=end")
        }

        do {
            let filler = String(repeating: "Paragraph.\n\n", count: 14)
            let web = try mount(filler + "Reference[^x]\n\n" + filler + "[^x]: Cost $x^2$ today", h)
            phase = "install"
            let observer = try BottomFootnoteObserver(web: web, window: h.window)
            observation = observer
            let ready = clock.now + .seconds(5)
            try observer.install(by: ready)
            phase = "ready"
            _ = try observer.wait(for: .ready, by: ready)
            phase = "arm"
            let point = try observer.read("arm", by: ready)
            try observer.require(point, for: .armed)
            phase = "move"
            let show = clock.now + .seconds(5)
            try h.moveMouse(to: NSPoint(x: point.x, y: point.y), in: web)
            moves += 1
            phase = "shown"
            let shown = try observer.wait(for: .shown, by: show)
            phase = "dismiss"
            let dismiss = clock.now + .seconds(5)
            try observer.require(observer.read("dismiss", by: dismiss), for: .dismissing)
            phase = "closed"
            let closed = try observer.wait(for: .closed, by: dismiss)
            log("MD2_FOOTNOTE_BOTTOM", "at=(\(point.x),\(point.y)) enter=\(shown.enter) attach=\(shown.attach) "
                + "dismissScroll=\(closed.scrollAfterDismissal) detach=\(closed.detach)")
        } catch {
            let web = h.descendants(WKWebView.self).first
            let detail = "type=\(type(of: error)) error=\(error) visible=\(h.window.isVisible) "
                + "sameWindow=\(web?.window === h.window) loading=\(web?.isLoading.description ?? "noWebView") "
                + "lastValid={\(observation?.last?.diagnostic ?? "none")}"
            log("MD2_FOOTNOTE_FIRST", detail)
            XCTFail("Bottom footnote \(phase) failed. \(detail)")
        }
    }

    @MainActor
    func testLiveUpdateClosesStaleTooltipAndFindSeesOnlyTheNewDefinition() throws {
        let h = InteractionTestWindow()
        defer { h.close() }
        let source = "Read here[^a]\n\n[^a]: original"
        let web = try mount(source, h, live: true)
        let hosting = try XCTUnwrap(h.window.contentView?.subviews.first as? NSHostingView<MarkdownPreviewView>)
        _ = try h.js("window.savedRef = \(ref); window.savedRef.focus(); true", web)
        try h.waitForPage("\(tip)?.getAttribute('aria-label') === 'original'", in: web, context: "original note")
        hosting.rootView = preview(source.replacingOccurrences(of: "original", with: "changed"), live: true)
        try h.waitForPage("!\(tip) && document.querySelector('section.footnotes li').textContent.includes('changed')",
                          in: web, context: "live update cleared old note")
        XCTAssertEqual(try h.js("window.savedRef === \(ref)", web) as? Bool, true)
        _ = try h.js("\(ref).blur(); \(ref).focus(); true", web)
        try h.waitForPage("\(tip)?.getAttribute('aria-label') === 'changed'", in: web, context: "updated definition")
        let coordinator = try XCTUnwrap(web.navigationDelegate as? MarkdownPreviewView.Coordinator)
        coordinator.runFindWhenReady("changed", in: web)
        try h.waitForPage("!\(tip) && \(PreviewFindRanges.count) === 1 && \(PreviewFindRanges.firstText) === 'changed'",
                          in: web, context: "Find dismisses preview and reveals the one real match")
    }

    @MainActor
    private func preview(_ source: String, live: Bool) -> MarkdownPreviewView {
        let rendered = MarkdownRenderer().render(source, assetMode: .appScheme)
        return MarkdownPreviewView(html: rendered.html, bodyHTML: rendered.body, baseURL: nil, liveUpdate: live,
            jumpHeadingID: .constant(nil), jumpFraction: .constant(nil), jumpAnchor: .constant(nil),
            findQuery: .constant(""), findNavigation: .constant(nil), focusToken: nil)
    }

    @MainActor
    private func mount(_ source: String, _ h: InteractionTestWindow, live: Bool = false) throws -> WKWebView {
        h.host(preview(source, live: live), width: 360, height: 320)
        let web = try XCTUnwrap(h.descendants(WKWebView.self).first)
        try h.waitForPage("!!\(ref) && innerWidth === 360", in: web, context: "narrow preview with footnote")
        return web
    }

    @MainActor
    private func capture(_ name: String, _ web: WKWebView) throws {
        guard let directory = ProcessInfo.processInfo.environment["MD2_INTERACTION_EVIDENCE_DIR"] else { return }
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = true
        let done = expectation(description: "capture \(name)")
        var screenshot: NSImage?
        web.takeSnapshot(with: configuration) { image, _ in screenshot = image; done.fulfill() }
        wait(for: [done], timeout: 8)
        let frame = try XCTUnwrap(screenshot?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: frame).representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }

    @MainActor
    private func midpoint(_ anchor: String, _ web: WKWebView, _ h: InteractionTestWindow) throws -> NSPoint {
        let xy = try XCTUnwrap(try h.js("""
            (() => {
                const box = \(anchor).getBoundingClientRect();
                return [box.x + box.width / 2, box.y + box.height / 2];
            })()
            """, web) as? [Double])
        return NSPoint(x: xy[0], y: xy[1])
    }
}

struct BottomFootnoteEvidence: Decodable {
    enum Stage: String { case ready, armed, shown, dismissing, closed }
    enum Verdict: Equatable { case pending, proved, failed(String) }

    let samePage: Bool
    let stable: Bool
    let nearBottom: Bool
    let hit: Bool
    let x: Double
    let y: Double
    let focused: Bool
    let arm: Int
    let enters: Int
    let enter: Int
    let validEnter: Bool
    let focusEnters: Int
    let cancel: String?
    let attach: Int
    let attaches: Int
    let detach: Int
    let visible: Bool
    let linked: Bool
    let described: Bool
    let content: Bool
    let above: Bool
    let dismissal: Int
    let scrollAfterDismissal: Int
    let advanced: Bool
    let tipCount: Int
    let diagnostic: String

    func verdict(for stage: Stage) -> Verdict {
        guard samePage else { return .failed("page replaced") }
        if stage == .ready || stage == .armed {
            guard stable else { return stage == .ready ? .pending : .failed("pre-scroll unstable at arm") }
            guard nearBottom, hit, x.isFinite, y.isFinite else { return .failed("bottom reference missed") }
            guard !focused, tipCount == 0, !linked else { return .failed("footnote already active") }
            return stage == .ready || arm > 0 ? .proved : .failed("hover not armed")
        }

        guard arm > 0, focusEnters == 0, enters <= 1 else { return .failed("unexpected focus or repeated hover") }
        guard enters == 0 || validEnter else { return .failed("hover target, coordinates, or trust mismatch") }
        if let cancel { return .failed(cancel) }
        guard attaches <= 1 else { return .failed("footnote attached repeatedly") }
        if stage == .shown {
            guard detach == 0 else { return .failed("footnote disappeared before dismissal scroll") }
            guard attach != 0 else { return .pending }
            guard enters == 1, attach > enter, enter > arm else { return .failed("attached without matching mouseover") }
            guard visible, nearBottom, content, above, tipCount == 1 else { return .failed("unexpected footnote content or placement") }
            return described ? .proved : .failed("footnote association missing")
        }

        guard dismissal > attach, attach > enter, enter > arm, enters == 1 else { return .failed("original footnote absent before scroll") }
        if stage == .dismissing { return .proved }
        guard detach != 0 else { return .pending }
        guard scrollAfterDismissal > dismissal, detach > scrollAfterDismissal, advanced else {
            return .failed("footnote disappeared without a new advancing scroll")
        }
        return tipCount == 0 && !linked ? .proved : .failed("footnote or association remained after scroll")
    }
}

@MainActor
private final class BottomFootnoteObserver {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private let web: WKWebView
    private let window: NSWindow
    private let coordinator: MarkdownPreviewView.Coordinator
    private let navigation: WKNavigation
    private let page: URL?
    private(set) var last: BottomFootnoteEvidence?
    private var active = true

    init(web: WKWebView, window: NSWindow) throws {
        self.web = web
        self.window = window
        coordinator = try XCTUnwrap(web.navigationDelegate as? MarkdownPreviewView.Coordinator)
        navigation = try XCTUnwrap(coordinator.documentLoader.currentNavigation)
        page = web.url
    }

    func install(by deadline: ContinuousClock.Instant) throws {
        guard try evaluate(Self.script, step: "install", by: deadline) as? Bool == true else {
            throw failure("install rejected")
        }
    }

    func stop() {
        active = false
        web.evaluateJavaScript("window.__md2BottomFootnote?.stop()", in: nil, in: .defaultClient, completionHandler: nil)
    }

    func wait(for stage: BottomFootnoteEvidence.Stage, by deadline: ContinuousClock.Instant) throws -> BottomFootnoteEvidence {
        while ContinuousClock.now < deadline {
            let sample = try read("snapshot", step: stage.rawValue, by: deadline)
            if try accepted(sample, for: stage) { return sample }
            InteractionTestWindow.deliverWindowEvents()
        }
        let reason = stage == .shown && last?.validEnter == true
            ? "deadline without attachment after mouseover"
            : "deadline at \(stage.rawValue)"
        throw failure(reason)
    }

    func require(_ sample: BottomFootnoteEvidence, for stage: BottomFootnoteEvidence.Stage) throws {
        guard try accepted(sample, for: stage) else { throw failure("incomplete \(stage.rawValue)") }
    }

    func read(_ action: String, step: String? = nil, by deadline: ContinuousClock.Instant) throws -> BottomFootnoteEvidence {
        let raw = try evaluate("window.__md2BottomFootnote?.\(action)()", step: step ?? action, by: deadline)
        guard let json = raw as? String,
              let sample = try? JSONDecoder().decode(BottomFootnoteEvidence.self, from: Data(json.utf8)) else {
            throw failure("invalid payload at \(step ?? action)")
        }
        last = sample
        return sample
    }

    private func accepted(_ sample: BottomFootnoteEvidence, for stage: BottomFootnoteEvidence.Stage) throws -> Bool {
        switch sample.verdict(for: stage) {
        case .proved: true
        case .pending: false
        case .failed(let reason): throw failure("\(stage.rawValue) \(reason)")
        }
    }

    private func evaluate(_ script: String, step: String, by deadline: ContinuousClock.Instant) throws -> Any? {
        guard ContinuousClock.now < deadline else { throw failure("deadline before \(step)") }
        var result: (Result<Any, Error>, ContinuousClock.Instant)?
        web.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self] reply in
            guard self?.active == true else { return }
            result = (reply, .now)
        }
        while result == nil, ContinuousClock.now < deadline {
            InteractionTestWindow.deliverWindowEvents()
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        guard web.window === window, window.isVisible else { throw failure("window changed at \(step)") }
        guard web.url == page, !web.isLoading, coordinator.isLoaded, web.navigationDelegate === coordinator else {
            throw failure("page or readiness changed at \(step)")
        }
        guard coordinator.documentLoader.currentNavigation === navigation else {
            throw failure("navigation changed at \(step)")
        }
        guard let (reply, received) = result else { throw failure("no JavaScript reply at \(step)") }
        guard received < deadline else { throw failure("JavaScript reply past deadline at \(step)") }
        switch reply {
        case .success(let value): return value
        case .failure(let error):
            let underlying = error as NSError
            throw failure("JavaScript error at \(step) \(underlying.domain)/\(underlying.code) "
                          + String(underlying.localizedDescription.prefix(160)))
        }
    }

    private func failure(_ reason: String) -> Failure {
        Failure(description: "bottom footnote \(reason) window=\(window.windowNumber) keyWindow=\(window.isKeyWindow) "
                + "last={\(last?.diagnostic ?? "none")}")
    }

    private static let script = #"""
        (() => {
            const ref = document.querySelector('sup.footnote-ref > a[href^="#fn-"]');
            const body = document.body, main = document.querySelector('main');
            if (!ref || !main || !body) return false;
            const tooltip = 'body > .md2-footnote-tooltip';
            const listeners = new AbortController();
            const listen = (type, action) => window.addEventListener(type, action,
                {capture:true, passive:true, signal:listeners.signal});
            let seq = 0, raf = 0, preY = 0, preScroll = 0, scrolls = 0, lastY = scrollY;
            let frameCount = 0, katexWidth = 0, beforeStable, previous, stable, arm = 0, point, enters = 0, enter = 0, enteredAt, validEnter = false, focusEnters = 0;
            let cancel = null, attach = 0, detach = 0, attaches = 0, original;
            let dismissal = 0, dismissY = 0, scrollAfterDismissal = 0;
            const events = [];
            function record(kind, ...values) {
                const now = performance.now();
                events.push([++seq, enteredAt == null ? null : Math.round(now - enteredAt), kind, ...values]);
                if (events.length > 24) events.shift();
                return seq;
            }
            const samePage = () => document.body === body && document.querySelector('main') === main
                && ref.isConnected && main.contains(ref);
            const rect = () => ref.getBoundingClientRect();
            const position = () => {
                const r = rect();
                return [scrollY, innerWidth, innerHeight, r.left, r.top, r.right, r.bottom];
            };
            const equal = (a, b) => a && b && a.every((v,i) => v === b[i]);
            function frame() {
                raf = 0;
                if (!samePage() || arm) return;
                ++frameCount;
                if (!preScroll) katexWidth = document.querySelector('section.footnotes .katex')?.getBoundingClientRect().width ?? 0;
                if (!preScroll && katexWidth > 0) {
                    preY = scrollY;
                    preScroll = record('preScroll', preY);
                    scrollBy(0, rect().bottom - innerHeight + 15);
                }
                if (scrolls && lastY > preY) {
                    const next = position();
                    if (equal(previous, next)) {
                        beforeStable = previous;
                        stable = next;
                        record('stable', ...next);
                        return;
                    }
                    previous = next;
                }
                raf = requestAnimationFrame(frame);
            }
            function cancelFrom(kind) {
                if (validEnter && !dismissal && !attach && !cancel) {
                    const ms = performance.now() - enteredAt;
                    cancel = kind + ' at ' + Math.round(ms) + 'ms before attachment (' +
                        (ms < 220 ? 'before' : 'at or after') + ' 220ms)';
                }
            }
            listen('scroll', e => {
                if (e.target !== document || !preScroll) return;
                ++scrolls;
                lastY = scrollY;
                const id = record('scroll', lastY);
                if (dismissal && lastY > dismissY && !scrollAfterDismissal) scrollAfterDismissal = id;
                if (document.activeElement !== ref) cancelFrom('scroll');
                previous = stable = null;
                if (!arm && !raf) raf = requestAnimationFrame(frame);
            });
            listen('mouseover', e => {
                if (!arm || e.target !== ref) return;
                const r = rect();
                if (++enters === 1) {
                    enteredAt = performance.now();
                    validEnter = e.isTrusted && e.buttons === 0 &&
                        Math.abs(e.clientX - point[0]) <= 1 && Math.abs(e.clientY - point[1]) <= 1 &&
                        e.clientX >= r.left && e.clientX < r.right && e.clientY >= r.top && e.clientY < r.bottom;
                }
                const id = record('mouseover', e.isTrusted, e.buttons, e.clientX, e.clientY);
                if (enters === 1) enter = id;
            });
            for (const type of ['mouseout','focusin','focusout','blur','resize','mousedown','click','selectionchange']) {
                listen(type, e => {
                    if (!arm) return;
                    const matches = e.target === ref;
                    if (['mouseout','focusin','focusout'].includes(type) && !matches) return;
                    if (type === 'focusin') ++focusEnters;
                    const collapsed = getSelection().isCollapsed;
                    record(type, matches, document.activeElement === ref, collapsed);
                    if (type !== 'focusin' && (type !== 'selectionchange' || !collapsed)) cancelFrom(type);
                });
            }
            const mutations = new MutationObserver(records => {
                for (const m of records) {
                    if (m.target === ref) { record('describe', ref.hasAttribute('aria-describedby')); continue; }
                    if (m.target === main) { record('main changed'); cancelFrom('main changed'); continue; }
                    for (const node of m.addedNodes) {
                        if (!node.matches?.('.md2-footnote-tooltip')) continue;
                        ++attaches;
                        const n = record('attach');
                        if (!original) { original = node; attach = n; }
                    }
                    for (const node of m.removedNodes) {
                        if (node === original) detach = record('detach');
                    }
                }
            });
            mutations.observe(body, {childList:true});
            mutations.observe(main, {childList:true});
            mutations.observe(ref, {attributes:true, attributeFilter:['aria-describedby']});
            function snapshot() {
                const r = rect(), x = (r.left + r.right) / 2, y = (r.top + r.bottom) / 2;
                const hit = r.width > 0 && r.height > 0 && document.elementFromPoint(x,y) === ref;
                const tipCount = document.querySelectorAll(tooltip).length;
                const linked = ref.hasAttribute('aria-describedby');
                const t = original?.getBoundingClientRect();
                const elapsed = enteredAt == null ? null : Math.round(performance.now() - enteredAt);
                const diagnostic = JSON.stringify({samePage: samePage(), frameCount, katexWidth,
                    katexPresent: !!document.querySelector('section.footnotes .katex'), preY, lastY, scrolls,
                    previous, beforeStable, stable, enters, validEnter, cancel, attach, detach,
                    hit, focused: document.activeElement === ref, collapsed: getSelection().isCollapsed,
                    find: !!document.querySelector('.md2-find-outline'), elapsed, events});
                return JSON.stringify({samePage: samePage(), stable: !!equal(stable,position()),
                    nearBottom: r.bottom > innerHeight - 20, hit, x, y, focused: document.activeElement === ref,
                    arm, enters, enter, validEnter, focusEnters, cancel, attach, attaches, detach, tipCount,
                    linked, described: !!original && ref.getAttribute('aria-describedby') === original.id,
                    visible: !!(original?.isConnected && t.width > 0 && t.height > 0 && getComputedStyle(original).visibility === 'visible'),
                    content: original?.getAttribute('aria-label') === 'Cost x^2 today', above: !!t && t.bottom < r.top,
                    dismissal, scrollAfterDismissal, advanced: scrollY > dismissY, diagnostic});
            }
            function stop() {
                mutations.disconnect();
                listeners.abort();
                cancelAnimationFrame(raf);
                delete window.__md2BottomFootnote;
            }
            listen('pagehide', stop);
            window.__md2BottomFootnote = {
                snapshot, stop,
                arm() {
                    const s = JSON.parse(snapshot());
                    if (s.samePage && s.stable && s.nearBottom && s.hit && !s.focused && !s.tipCount && !s.linked) {
                        point = [s.x, s.y];
                        arm = record('arm', ...point);
                    }
                    return snapshot();
                },
                dismiss() {
                    if (samePage() && original?.isConnected && original === document.querySelector(tooltip) && !detach
                        && ref.getAttribute('aria-describedby') === original.id) {
                        dismissY = scrollY;
                        dismissal = record('dismissScroll', dismissY);
                        scrollBy(0,80);
                    }
                    return snapshot();
                }
            };
            raf = requestAnimationFrame(frame);
            return true;
        })()
        """#
}
