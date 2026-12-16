import AppKit
import MD2Core
import SwiftUI
import WebKit
import XCTest
@testable import MD2App

final class PreviewGUIDiagnosticTests: XCTestCase {
    @MainActor private final class SnapshotPageLoad: NSObject, WKNavigationDelegate {
        var finished = false
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
    }

    @MainActor func testTrackSnapshotsUseTheBoundMainFrameReply() throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: configuration)
        let snapshots = PreviewTrackSnapshotReplies(web: web)
        let messages = configuration.userContentController
        messages.add(snapshots, contentWorld: .page, name: PreviewTrackSnapshotReplies.name)
        defer { messages.removeScriptMessageHandler(forName: PreviewTrackSnapshotReplies.name, contentWorld: .page) }
        let load = SnapshotPageLoad()
        web.navigationDelegate = load
        web.loadHTMLString("<!doctype html><p>snapshot fixture</p>", baseURL: nil)
        let deadline = ContinuousClock.now + .seconds(5)
        while !load.finished, ContinuousClock.now < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        _ = try XCTUnwrap(load.finished ? web : nil)
        XCTAssertNil(web.window)
        let result = try XCTUnwrap(snapshots.request("""
            window.webkit.messageHandlers.\(PreviewTrackSnapshotReplies.name)
                .postMessage({token: "different request", payload: "wrong"});
            return document.querySelector('p').textContent;
            """))
        XCTAssertEqual(try result.get(), "snapshot fixture")
        XCTAssertThrowsError(try XCTUnwrap(snapshots.request("throw new Error('read failed');")).get())

        let start = ContinuousClock.now
        let replyDeadline = start + .seconds(5)
        var reply = PreviewInteractionReply(token: "first", deadline: replyDeadline)
        let packet: [String: Any] = ["token": "first", "value": 0, "frames": 22]
        reply.receive(["token": "old", "value": 1, "frames": 22], mainFrame: true, now: start)
        reply.receive(packet, mainFrame: false, now: start)
        reply.receive(packet, mainFrame: true, now: replyDeadline)
        XCTAssertNil(reply.sample)
        reply.receive(packet, mainFrame: true, now: start)
        reply.receive(["token": "first", "value": 1, "frames": 23], mainFrame: true, now: start)
        XCTAssertEqual(reply.sample?.value as? Int, 0)
        XCTAssertEqual(reply.sample?.frames, 22)

        let boundaries = try XCTUnwrap(snapshots.request("""
            \(PreviewInteraction.scrollStability)
            const stability = stableScroll();
            const initial = stability.sample(0, 10);
            const short = stability.sample(349, 10);
            stability.reset(); // A scroll event at the same offset also restarts the interval.
            const afterEvent = stability.sample(350, 10);
            const shortAgain = stability.sample(699, 10);
            const changed = stability.sample(700, 11);
            const settled = stability.sample(1050, 11);
            let nonfinite = false;
            try { stability.sample(1060, Infinity); } catch (_) { nonfinite = true; }
            return String(initial === null && short === null && afterEvent === null &&
                shortAgain === null && changed === null && settled === 11 && nonfinite);
            """))
        XCTAssertEqual(try boundaries.get(), "true")

        let center = try XCTUnwrap(snapshots.request("""
            const newTarget = () => ({isConnected: true, contains: hit => hit === 1,
                getBoundingClientRect: () => ({x: 5, y: 5, left: 5, top: 5, width: 10, height: 10})});
            const link = newTarget(), replacement = newTarget();
            const document = {elementFromPoint: () => 1}, innerWidth = 100, innerHeight = 100;
            const fixture = {point: [10, 10]};
            \(PreviewContextMenuGUITests.samePointCheck)
            const first = center(link);
            const second = center(link);
            previous = undefined;
            const beforeReplacement = center(link);
            link.isConnected = false;
            let rejected = false;
            try { center(link, replacement); } catch (_) { rejected = true; }
            return String(first === null && second === fixture.point && beforeReplacement === null && rejected);
            """))
        XCTAssertEqual(try center.get(), "true")
    }

    @MainActor func testModeSwitchOwnsItsCaptureAndRejectsLateOrReplacedPages() throws {
        let source = (1...100).map { "Ordinary draft paragraph \($0)." }.joined(separator: "\n\n")
        let rendered = MarkdownRenderer().render(source, assetMode: .appScheme)
        let reader = PreviewViewportReader()
        let preview = MarkdownPreviewView(html: rendered.html, bodyHTML: rendered.body, baseURL: nil,
            jumpHeadingID: .constant(nil), jumpFraction: .constant(nil),
            jumpAnchor: .constant(ViewportAnchor(sourceLine: 91)), viewportReader: reader,
            findQuery: .constant(""), findNavigation: .constant(nil), focusToken: nil)
        let host = NSHostingView(rootView: preview)
        host.frame = NSRect(x: 0, y: 0, width: 980, height: 650)
        func findWeb(_ view: NSView) -> WKWebView? {
            if let web = view as? WKWebView { return web }
            return view.subviews.lazy.compactMap(findWeb).first
        }
        func wait<T>(_ result: () -> T?) throws -> T {
            let deadline = ContinuousClock.now + .seconds(5)
            while host.window == nil, .now < deadline {
                if let value = result() { return value }
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
            throw CocoaError(.coderInvalidValue)
        }
        let web = try wait {
            host.layoutSubtreeIfNeeded()
            guard let web = findWeb(host), web.window == nil,
                  (web.navigationDelegate as? MarkdownPreviewView.Coordinator)?.viewportIsReady == true
            else { return nil as WKWebView? }
            return web
        }
        let coordinator = try XCTUnwrap(web.navigationDelegate as? MarkdownPreviewView.Coordinator)
        func js(_ source: String) throws -> Any? {
            var result: Result<Any?, Error>?
            web.evaluateJavaScript(source) { value, error in
                result = error.map(Result.failure) ?? .success(value)
            }
            return try wait { result }.get()
        }
        func modeCapture() throws -> [PreviewViewportReader.Position?] {
            var positions: [PreviewViewportReader.Position?] = []
            reader.positionForModeSwitch { positions.append($0) }
            return try wait { positions.isEmpty ? nil : positions }
        }

        let passiveLine = try js("window.__md2CaptureAnchor().line") as? Int
        let passive = try XCTUnwrap(modeCapture().first ?? nil)
        XCTAssertEqual(passive.anchor.sourceLine, try XCTUnwrap(passiveLine))
        XCTAssertFalse(passive.movedFromAnchor)
        let moved = try js("""
            (() => {
                const target = document.querySelector('[data-md2-source-line="143"]');
                const before = scrollY;
                scrollTo(0, target.getBoundingClientRect().top + scrollY - Math.min(64, innerHeight * 0.25) + 4);
                const witness = window.__md2CaptureAnchor();
                return scrollY > before + 300 && witness.movedFromAnchor && witness.line === 143;
            })()
            """)
        XCTAssertEqual(moved as? Bool, true)

        var outgoing: [PreviewViewportReader.Position?] = []
        var routine: [PreviewViewportReader.Position?] = []
        reader.positionForModeSwitch { outgoing.append($0) }
        reader.currentPosition { routine.append($0) }
        try wait { !outgoing.isEmpty && !routine.isEmpty ? () : nil }
        XCTAssertEqual(outgoing.count, 1)
        XCTAssertEqual(outgoing[0]?.anchor.sourceLine, 143)
        XCTAssertTrue(outgoing[0]?.movedFromAnchor == true)
        XCTAssertEqual(routine[0]?.anchor.sourceLine, 143)

        // Keep the real page's answer, but postpone it past the existing
        // deadline. A subsequent round trip drains the delayed response.
        _ = try js("""
            window.savedCapture = window.__md2CaptureAnchor;
            window.__md2CaptureAnchor = () => {
                const deadline = performance.now() + 650;
                while (performance.now() < deadline) {}
                return window.savedCapture();
            };
            true;
            """)
        var late: [PreviewViewportReader.Position?] = []
        reader.positionForModeSwitch { late.append($0) }
        try wait { late.isEmpty ? nil : () }
        XCTAssertNil(late[0])
        XCTAssertEqual(coordinator.modeCaptureOutcome, .timedOut)
        _ = try js("window.__md2CaptureAnchor = window.savedCapture; true")
        XCTAssertEqual(late.count, 1)

        var replaced: [PreviewViewportReader.Position?] = []
        reader.positionForModeSwitch { replaced.append($0) }
        coordinator.beginLoading()
        try wait { replaced.isEmpty ? nil : () }
        XCTAssertNil(replaced[0])
        XCTAssertEqual(coordinator.modeCaptureOutcome, .stale)
        XCTAssertTrue(try modeCapture().allSatisfy { $0 == nil })
        XCTAssertEqual(coordinator.modeCaptureOutcome, .unavailable)
        XCTAssertNil(web.window)
    }

    @MainActor func testFootnoteWidthRejectsRealOverflowAndUnprovedViewports() throws {
        for fixtureScrollbarWidth in [11, 19] {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 360, height: 320), configuration: configuration)
            web.loadHTMLString("""
                <!doctype html><html><head>
                <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
                <style>:root { overflow-y: scroll; } ::-webkit-scrollbar { width: \(fixtureScrollbarWidth)px; }
                body { margin: 0; } main { height: 1800px; }</style>
                </head><body><main><sup class="footnote-ref"><a href="#note">1</a></sup></main></body></html>
                """, baseURL: nil)
            let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
            func allowCallbacks() throws {
                guard web.window == nil, DispatchTime.now().uptimeNanoseconds < deadline
                else { throw CocoaError(.coderInvalidValue) }
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
            while web.isLoading || web.url == nil { try allowCallbacks() }

            var result: Result<Any, Error>?
            web.callAsyncJavaScript("""
                const measure = () => \(FootnoteViewportProof.snapshot);
                const normal = measure(), overflow = [];
                const box = document.createElement('div');
                box.style.cssText = 'position:absolute;top:0;left:0;height:1px';
                document.body.appendChild(box);
                for (const width of [normal.clientWidth + 1, normal.innerWidth, normal.innerWidth + 4]) {
                    box.style.width = width + 'px';
                    overflow.push(measure());
                }
                box.remove();
                return {normal, overflow, restored: measure()};
                """, arguments: [:], in: nil, in: .page) { result = $0 }
            while result == nil { try allowCallbacks() }
            let observations = try XCTUnwrap(try XCTUnwrap(result).get() as? [String: Any])
            let normal = try XCTUnwrap(try FootnoteViewportProof.decode(observations["normal"]))
            let restored = try XCTUnwrap(try FootnoteViewportProof.decode(observations["restored"]))
            let edges = [12.0, 40, Double(normal.clientWidth) - 12, 90]
            XCTAssertEqual(normal.innerWidth - normal.clientWidth, fixtureScrollbarWidth)
            XCTAssertEqual(normal.failures(after: restored, tooltipEdges: edges, pageZoom: 1), [])
            let overflow = try XCTUnwrap(observations["overflow"] as? [[String: Any]])
            XCTAssertEqual(overflow.count, 3)
            for (value, width) in zip(overflow, [normal.clientWidth + 1, normal.innerWidth, normal.innerWidth + 4]) {
                let sample = try XCTUnwrap(try FootnoteViewportProof.decode(value))
                XCTAssertEqual(sample.scrollWidth, width)
                XCTAssertTrue(normal.failures(after: sample, tooltipEdges: edges, pageZoom: 1).contains("horizontalOverflow"))
            }

            var changed = normal
            changed.rootScrolls = false
            XCTAssertTrue(normal.failures(after: changed, tooltipEdges: edges, pageZoom: 1).contains("root"))
            changed = normal
            changed.standardsMode = false
            XCTAssertTrue(normal.failures(after: changed, tooltipEdges: edges, pageZoom: 1).contains("root"))
            changed = normal
            changed.verticalScrollAllowed = false
            XCTAssertTrue(normal.failures(after: changed, tooltipEdges: edges, pageZoom: 1).contains("verticalScroll"))
            changed = normal
            changed.visual?.scale = 2
            XCTAssertTrue(normal.failures(after: changed, tooltipEdges: edges, pageZoom: 1).contains("viewport"))
            changed = normal
            changed.visual?.offsetLeft = 1
            XCTAssertTrue(normal.failures(after: changed, tooltipEdges: edges, pageZoom: 1).contains("viewport"))
            changed = normal
            changed.visual?.offsetTop = 1
            XCTAssertTrue(normal.failures(after: changed, tooltipEdges: edges, pageZoom: 1).contains("viewport"))
            changed = normal
            changed.visual = nil
            XCTAssertTrue(normal.failures(after: changed, tooltipEdges: edges, pageZoom: 1).contains("viewport"))
            XCTAssertTrue(normal.failures(after: normal, tooltipEdges: edges, pageZoom: 2).contains("viewport"))
            changed = normal
            changed.boxes[2][2] -= 1
            XCTAssertTrue(normal.failures(after: changed, tooltipEdges: edges, pageZoom: 1).contains("layout"))
            XCTAssertTrue(normal.failures(after: normal, tooltipEdges: [12, 40, Double(normal.clientWidth) - 9, 90],
                                          pageZoom: 1).contains("tooltipBounds"))
        }
    }

    @MainActor func testNativeInventoryBindsTheReviewedImageLabelLanguage() throws {
        func inventory(language: AppLanguage) throws -> [[String]] {
            let source = try XCTUnwrap(PreviewScrollTrackGroup.Input.findRead.markdown)
            let rendered = MarkdownRenderer().render(source, assetMode: .appScheme)
            let preview = MarkdownPreviewView(html: rendered.html, bodyHTML: rendered.body, baseURL: nil,
                showsFrontMatter: false, jumpHeadingID: .constant(nil), jumpFraction: .constant(nil),
                jumpAnchor: .constant(nil), findQuery: .constant(""), findNavigation: .constant(nil), focusToken: nil,
                localImageMissingLabel: L10n.text(.imageNotFound, language: language),
                remoteImageUnavailableLabel: L10n.text(.remoteImageUnavailable, language: language),
                remoteImageBlockedLabel: L10n.text(.remoteImageBlocked, language: language),
                genericImageLoadFailedLabel: L10n.text(.imageLoadFailed, language: language),
                mermaidViewerLanguage: language)
            let host = NSHostingView(rootView: preview)
            host.frame = NSRect(x: 0, y: 0, width: 420, height: 650)
            let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
            func findWeb(_ view: NSView) -> WKWebView? {
                if let web = view as? WKWebView { return web }
                return view.subviews.lazy.compactMap(findWeb).first
            }
            while host.window == nil, DispatchTime.now().uptimeNanoseconds < deadline {
                host.layoutSubtreeIfNeeded()
                if let web = findWeb(host), web.window == nil,
                   (web.navigationDelegate as? MarkdownPreviewView.Coordinator)?.isLoaded == true {
                    XCTAssertFalse(web.configuration.websiteDataStore.isPersistent)
                    return PreviewScrollTrackGroup.nativeRegistration(web.configuration.userContentController.userScripts)
                }
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
            throw ClipboardFault.context
        }
        let chinese = try inventory(language: PreviewScrollTrackGroup.reviewedPreviewLanguage)
        let english = try inventory(language: .english)
        let pinned = PreviewScrollTrackGroup.Input.findRead.reviewedInventory.native
        func matches(_ rows: [[String]]) -> Bool {
            PreviewScrollTrackGroup.digest(PreviewScrollTrackGroup.nativeInventoryBytes(rows)) == pinned
        }
        guard chinese.count == 10, english.count == 10 else {
            XCTFail("Unexpected inventory counts: reviewed=\(chinese.count) English=\(english.count)")
            return
        }
        let frozenMatches = matches(chinese)
        let slots = PreviewScrollTrackGroup.reviewedNativeSlotMatches(chinese)
        let legacyMatches = try PreviewScrollTrackGroup.digest(JSONEncoder().encode(chinese)) == pinned
        print("MD2_NATIVE_INVENTORY canonical=\(frozenMatches) foundation=\(legacyMatches) "
              + "metadataMatchIndices=\(slots.metadata) sourceMatchIndices=\(slots.source)")
        XCTAssertTrue(frozenMatches, "Chinese image labels reproduce the already-reviewed inventory")
        XCTAssertEqual(slots.metadata, Array(0..<10))
        XCTAssertEqual(slots.source, Array(0..<10))
        XCTAssertFalse(matches(english), "English image labels differ from the already-reviewed inventory")
        XCTAssertEqual(PreviewScrollTrackGroup.reviewedNativeSlotMatches(english).source, Array(0..<10).filter { $0 != 1 })
        XCTAssertEqual(Array(zip(chinese, english).enumerated().compactMap { offset, pair in
            pair.0 == pair.1 ? nil : offset
        }), [1])
        XCTAssertTrue(chinese.map { Array($0.prefix(3)) } == english.map { Array($0.prefix(3)) })
        for change in ["source", "order", "injection", "scope", "trailingNewline"] {
            var changed = chinese
            switch change {
            case "source": changed[1][3].append(" ")
            case "order": changed.swapAt(1, 2)
            case "injection": changed[1][1] = String(WKUserScriptInjectionTime.atDocumentEnd.rawValue)
            case "scope": changed[1][2] = "all"
            default: changed[1][3].append("\n")
            }
            XCTAssertFalse(matches(changed), change)
        }
        // Changing only the injected native overlay width must look like a
        // slot-zero source change. This counterfactual never enters the gate.
        let overlayWidth = PreviewScrollTrackGroup.nativeOverlayWidth
        let clause = PreviewScrollTrackGroup.overlayWidthClause(overlayWidth)
        let alternate = PreviewScrollTrackGroup.overlayWidthClause(overlayWidth == 15 ? 16 : 15)
        let source = chinese[0][3]
        let parts = source.components(separatedBy: clause)
        guard parts.count == 2 else {
            XCTFail("The reviewed preview has no unique native overlay-width use")
            return
        }
        var changedWidth = chinese
        changedWidth[0][3] = parts.joined(separator: alternate)
        XCTAssertFalse(matches(changedWidth))
        let widthSlots = PreviewScrollTrackGroup.reviewedNativeSlotMatches(changedWidth)
        XCTAssertEqual(widthSlots.metadata, Array(0..<10))
        XCTAssertEqual(widthSlots.source, Array(1..<10))
        changedWidth[0][3] = parts.joined(separator: clause)
        XCTAssertTrue(matches(changedWidth))
    }

    @MainActor func testOrdinaryKeyWindowActivationUsesStateAfterTheFirstEventDrain() {
        for (ownsWindow, afterKey, expectedRequests) in [(true, false, 1), (true, true, 0), (false, false, 0)] {
            var key = true
            var order: [String] = []
            let requested = InteractionTestWindow.prepareOrdinaryKeyWindow(deliverEvents: {
                order.append("events")
                key = afterKey
            }, windowState: {
                order.append("sample")
                return (ownsWindow, key)
            }, activate: { order.append("activate") })
            XCTAssertEqual(requested, expectedRequests == 1)
            XCTAssertEqual(order, ["events", "sample"] + (expectedRequests == 1 ? ["activate"] : []))
        }
        var activation = InteractionTestWindow.OrdinaryWindowActivation()
        var attempts = 0
        for key in [true, false, false] {
            activation.update(deliverEvents: {}, windowState: { (true, key) }, activate: { attempts += 1 })
            XCTAssertEqual(activation.requested, !key)
        }
        XCTAssertEqual(attempts, 1, "Only a later loss of this fixture's key window needs activation")
        let window = NSObject(), web = NSObject(), coordinator = NSObject(), navigation = NSObject()
        let replacedWindow = NSObject(), replacedNavigation = NSObject()
        let url = URL(fileURLWithPath: "/synthetic-preview")
        func page(_ owner: NSObject, _ load: NSObject) -> PreviewInteractionIdentity {
            PreviewInteractionIdentity(window: ObjectIdentifier(owner), web: ObjectIdentifier(web),
                coordinator: ObjectIdentifier(coordinator), navigation: ObjectIdentifier(load),
                documentURL: url, webURL: url, active: true, textRevision: 1, sourceRevision: 2)
        }
        let original = page(window, navigation)
        XCTAssertNotEqual(original, page(window, replacedNavigation))
        XCTAssertNotEqual(original, page(replacedWindow, navigation))
        var ready = true
        XCTAssertFalse(PreviewInteraction.afterWindowEvents({ ready = false }, sample: { ready }))
        XCTAssertTrue(NarrowFindClose.sameOwner(ObjectIdentifier(window),
                                               [ObjectIdentifier(window), ObjectIdentifier(window)]))
        XCTAssertFalse(NarrowFindClose.sameOwner(ObjectIdentifier(window),
                                                [ObjectIdentifier(window), ObjectIdentifier(replacedWindow)]))
        XCTAssertEqual(NarrowFindClose.removal(sourceVisible: true, originalAttached: false, allQueries: 0), .sourceVisible)
        XCTAssertEqual(NarrowFindClose.removal(sourceVisible: false, originalAttached: true, allQueries: 0), .originalAttached)
        // A hidden or rebuilt same-name field is included by the all-tree query.
        XCTAssertEqual(NarrowFindClose.removal(sourceVisible: false, originalAttached: false, allQueries: 1), .remainingFields)
        XCTAssertNil(NarrowFindClose.removal(sourceVisible: false, originalAttached: false, allQueries: 0))
        XCTAssertNil(NarrowFindClose.removal(sourceVisible: nil, originalAttached: false, allQueries: 0))

        func state(_ page: PreviewInteractionIdentity = original, key: PreviewMenuWindowState.Key = .original,
                   active: Bool = true, visible: Bool = true, hidden: Bool = false, closed: Bool = false,
                   otherDocument: Bool = false) -> PreviewMenuWindowState {
            PreviewMenuWindowState(samePage: page == original, mounted: page.window == original.window,
                active: active, visible: visible, hidden: hidden, loaded: true, key: key,
                closed: closed, otherDocument: otherDocument)
        }
        var tracking = BoundPreviewMenu()
        let transition = state(key: .other, visible: false)
        XCTAssertFalse(tracking.observe(transition, evaluation: .awaiting))
        XCTAssertFalse(tracking.observe(transition, evaluation: .pending))
        XCTAssertTrue(tracking.bound)
        XCTAssertTrue(tracking.observe(transition, evaluation: .completed))
        tracking.end()
        XCTAssertFalse(tracking.restore(transition, expired: false))
        XCTAssertTrue(tracking.restore(state(), expired: false))
        XCTAssertNil(tracking.failure)

        for (sample, result, error): (PreviewMenuWindowState, BoundPreviewMenu.Evaluation, BoundPreviewMenu.Failure) in [
            (state(), .noMatch, .differentMenu),
            (state(), .failed, .evaluation),
            (state(), .pending, .unfinished),
            (state(page(window, replacedNavigation)), .completed, .page),
            (state(page(replacedWindow, navigation)), .completed, .page),
            (state(key: .other, otherDocument: true), .completed, .key),
            (state(active: false), .completed, .foreground),
            (state(hidden: true), .completed, .foreground),
            (state(closed: true), .completed, .closed)
        ] {
            var rejected = BoundPreviewMenu()
            XCTAssertFalse(rejected.observe(sample, evaluation: result))
            rejected.end()
            XCTAssertFalse(rejected.restore(state(), expired: false))
            XCTAssertEqual(rejected.failure, error)
        }
        var lostKey = BoundPreviewMenu()
        XCTAssertTrue(lostKey.observe(transition, evaluation: .completed))
        lostKey.end()
        XCTAssertFalse(lostKey.restore(transition, expired: true))
        XCTAssertEqual(lostKey.failure, .notRestored)
        XCTAssertFalse(lostKey.restore(state(), expired: false))
    }

    @MainActor func testReviewedNativeInventoryHasExactWireBytesIndependentOfJSONFormatting() throws {
        let input = [["/", "\\", "\"", "\u{08}", "\t", "\n", "\u{0c}", "\r", "\u{0}", "\u{1f}", "汉"]]
        let frozen = Data(#"[["\/","\\","\"","\b","\t","\n","\f","\r","\u0000","\u001f","汉"]]"#.utf8)
        XCTAssertTrue(PreviewScrollTrackGroup.nativeInventoryBytes(input) == frozen)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        let alternative = try encoder.encode(input)
        XCTAssertNotEqual(alternative, frozen)
        let sameInput = try JSONDecoder().decode([[String]].self, from: alternative)
        XCTAssertTrue(PreviewScrollTrackGroup.nativeInventoryBytes(sameInput) == frozen)
        let changedSource = [["/", "\\", "\"", "\u{08}", "\t", "\n", "\u{0c}", "\r", "\u{0}", "\u{1f}", "汉\n"]]
        XCTAssertFalse(PreviewScrollTrackGroup.nativeInventoryBytes(changedSource) == frozen)
    }

    @MainActor func testTrackReadinessRequiresEveryExistingSampleCondition() {
        let before = [160.0, 6000, 610, 720, 703, 610]
        let after = [160.0, 5980, 610, 720, 720, 610]
        XCTAssertEqual(PreviewScrollTrackGroup.viewportDifference(after, before), "scrollHeight:-20.0,clientWidth:17.0")
        XCTAssertEqual(PreviewScrollTrackGroup.viewportDifference(before, before), "none")
        XCTAssertEqual(PreviewScrollTrackGroup.viewportDifference([], before), "unavailable")
        let oldLayout = #"["fixture A",[0,0,703,6000],[0,0,680,5900],1,1]"#
        let newLayout = #"["fixture B",[0,0,720,5980],[0,0,680,5900],1,1]"#
        XCTAssertEqual(PreviewScrollTrackGroup.layoutDifferences(newLayout, oldLayout), ["visibleText", "bodyBox"])
        XCTAssertEqual(PreviewScrollTrackGroup.layoutDifferences(oldLayout, oldLayout), [])
        XCTAssertEqual(PreviewScrollTrackGroup.layoutDifferences("fixture A", oldLayout), ["unavailable"])

        func evidence(samples: Int = 32, stable: Int = 3, beyond: Bool = true,
                      scrollDelta: Int = 1, samePosition: Bool = true,
                      scrollEvents: Int = 1, scrollEnds: Int = 1) -> PreviewScrollTrackProbe.ClickReadiness {
            .init(samples: samples, stableComparisons: stable, beyondTarget: beyond, scrollDelta: scrollDelta,
                  sameLastPosition: samePosition, scrollEvents: scrollEvents, scrollEnds: scrollEnds)
        }
        XCTAssertNil(evidence().firstMissing)
        XCTAssertEqual(evidence(samples: 31, scrollEnds: 0).firstMissing, .samples)
        XCTAssertEqual(evidence(stable: 2).firstMissing, .stable)
        XCTAssertEqual(evidence(beyond: false).firstMissing, .target)
        XCTAssertEqual(evidence(scrollDelta: 0).firstMissing, .scrollDelta)
        XCTAssertEqual(evidence(samePosition: false).firstMissing, .lastPosition)
        XCTAssertEqual(evidence(scrollEvents: 0).firstMissing, .scrollEvent)
        XCTAssertEqual(evidence(scrollEnds: 0).firstMissing, .scrollEnd)
        XCTAssertEqual(evidence(scrollEnds: 2).firstMissing, .scrollEnd)

        // A write that reaches the wrong position before hover cannot reach
        // dispatch. A later write is rejected even with complete click samples.
        let wake = ["scrollTo": 0], independentWrite = ["scrollTo": 1]
        XCTAssertTrue(PreviewScrollTrackProbe.matchesHoverPosition(153, expected: 152))
        XCTAssertFalse(PreviewScrollTrackProbe.matchesHoverPosition(722, expected: 152))
        XCTAssertEqual(PreviewScrollTrackProbe.witnessFailure(before: wake, after: nil), .trackUnproven)
        XCTAssertEqual(PreviewScrollTrackProbe.witnessFailure(before: nil, after: independentWrite), .trackUnproven)
        XCTAssertNil(PreviewScrollTrackProbe.witnessFailure(before: wake, after: wake))
        XCTAssertNil(evidence().firstMissing)
        XCTAssertEqual(PreviewScrollTrackProbe.witnessFailure(before: wake, after: independentWrite), .bodyPointerDown)

        XCTAssertTrue(evidence(beyond: false).rejectsRolledBackRelease(reviewed: false, crossedOnRelease: true))
        XCTAssertFalse(evidence(beyond: false).rejectsRolledBackRelease(reviewed: true, crossedOnRelease: true))
        XCTAssertFalse(evidence(beyond: false).rejectsRolledBackRelease(reviewed: false, crossedOnRelease: false))
        XCTAssertFalse(evidence().rejectsRolledBackRelease(reviewed: false, crossedOnRelease: true))
        let incomplete = [
            evidence(samples: 31, beyond: false), evidence(stable: 2, beyond: false),
            evidence(beyond: false, scrollDelta: 0), evidence(beyond: false, samePosition: false),
            evidence(beyond: false, scrollEvents: 0), evidence(beyond: false, scrollEnds: 0),
            evidence(beyond: false, scrollEnds: 2)
        ]
        XCTAssertTrue(incomplete.allSatisfy { !$0.rejectsRolledBackRelease(reviewed: false, crossedOnRelease: true) })
    }

    @MainActor func testHiddenTrackPreservesTheOriginalViewportAndLayout() throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 420, height: 650), configuration: configuration)
        web.loadHTMLString("""
            <!doctype html><html><head>
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
            <style>:root { overflow-y: scroll; } body { margin: 0; } main { height: 1800px; }</style>
            </head><body><main>Scrollable fixture</main></body></html>
            """, baseURL: nil)
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        func allowCallbacks() throws {
            guard web.window == nil, DispatchTime.now().uptimeNanoseconds < deadline
            else { throw CocoaError(.coderInvalidValue) }
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        while web.isLoading || web.url == nil { try allowCallbacks() }

        var result: Result<Any, Error>?
        web.callAsyncJavaScript("""
            const rect = element => {
                const r = element.getBoundingClientRect();
                return [r.x + scrollX, r.y + scrollY, r.width, r.height];
            };
            const layout = () => JSON.stringify([document.body.innerText, rect(document.body),
                rect(document.querySelector('main')), devicePixelRatio, visualViewport.scale]);
            scrollTo(0, 160);
            const before = layout(), visible = \(PreviewScrollTrackProbe.trackState);
            const viewport = \(PreviewScrollTrackProbe.hideTrackScript);
            const hidden = \(PreviewScrollTrackProbe.trackState), sameLayout = before === layout();
            const style = document.head.lastElementChild;
            const hiddenY = scrollY;
            scrollTo(0, 180);
            const programmaticPosition = scrollY;
            style.textContent = ':root { overflow-y: hidden; scrollbar-gutter: auto; }';
            const missingGutter = \(PreviewScrollTrackProbe.trackState);
            style.textContent = ':root { scrollbar-width: none; }';
            const removed = \(PreviewScrollTrackProbe.trackState);
            style.textContent = ':root { scrollbar-gutter: stable; }';
            const gutterOnly = \(PreviewScrollTrackProbe.trackState);
            return {viewport, visible, hidden, sameLayout, hiddenY, programmaticPosition,
                missingGutter, removed, gutterOnly};
            """, arguments: [:], in: nil, in: .page) { result = $0 }
        while result == nil { try allowCallbacks() }
        let evidence = try XCTUnwrap(try XCTUnwrap(result).get() as? [String: Any])
        let viewport = try XCTUnwrap(evidence["viewport"] as? [[Double]])
        XCTAssertEqual(viewport.count, 2)
        XCTAssertEqual(viewport.first, viewport.last)
        XCTAssertEqual(evidence["sameLayout"] as? Bool, true)
        XCTAssertEqual(evidence["visible"] as? String, "visible")
        XCTAssertEqual(evidence["hidden"] as? String, "reservedHidden")
        XCTAssertEqual(evidence["hiddenY"] as? Int, 160)
        XCTAssertEqual(evidence["programmaticPosition"] as? Int, 180,
                       "The probe still positions and wakes the document before the native click")
        XCTAssertEqual(evidence["missingGutter"] as? String, "unproved")
        XCTAssertEqual(evidence["removed"] as? String, "unproved")
        XCTAssertEqual(evidence["gutterOnly"] as? String, "visible")
    }

    @MainActor func testScrollEndTraceSeparatesCrossLayerIdentityAndTrialOrder() throws {
        final class TestHost {}
        let windows = PreviewScrollTrackGroup.WindowIdentities()
        var first: TestHost? = TestHost()
        weak var original = first
        let firstID = windows.identity(of: try XCTUnwrap(first))
        XCTAssertTrue(windows.identity(of: try XCTUnwrap(first)) === firstID)
        first = nil
        XCTAssertNil(original)
        let next = TestHost()
        let nextID = windows.identity(of: next)
        XCTAssertFalse(firstID === nextID)
        XCTAssertTrue(windows.identity(of: next) === nextID)

        let page = URL(string: "md2-doc://document/AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA/index.html")!
        let fixture = try StyleOrderSyntheticPage(.bare, .light, order: "gj", page: page)
        let trace = try XCTUnwrap(fixture.call(PreviewScrollTrackProbe.scrollEndTraceScript + "\n" + """
            const owner = {}, root = {}, view = {}, foreign = {};
            const trace = makeScrollEndTrace(owner, root, view);
            const crossing = {target: owner, isTrusted: true};
            trace.observe(crossing, 2, true, true, true, owner, root);
            trace.observe(crossing, 0, true, true, true, owner, root);
            trace.observe(crossing, 1, true, true, true, owner, root);
            trace.observe(crossing, 0, true, true, true, owner, root);
            trace.observe({target: owner, isTrusted: true}, 0, true, true, true, owner, root);
            trace.observe({target: root, isTrusted: true}, 1, false, false, false, owner, root);
            trace.observe({target: view, isTrusted: true}, 2, true, false, false, owner, root);
            trace.observe({target: {}, isTrusted: false}, 0, true, true, false, foreign, root);
            return trace.snapshot(true, owner, root);
            """, [:]) as? [String: Any])
        XCTAssertEqual(trace["layers"] as? [Int], [4, 2, 2])
        XCTAssertEqual(trace["identity"] as? [Int], [5, 1, 1, 1, 1])
        XCTAssertEqual(trace["phases"] as? [Int], [1, 1, 1, 2])
        XCTAssertEqual(trace["targets"] as? [Int], [2, 1, 1, 1])
        XCTAssertEqual(trace["armed"] as? Bool, true)
        XCTAssertEqual(trace["samePage"] as? Bool, true)
        XCTAssertEqual(trace["hasRoot"] as? Bool, true)
    }

    func testPageWaitSummaryOnlyEmitsAllowlistedStatesAndBooleanFields() {
        let observation = PageWaitObservation.narrow(.link)
        let summary = observation.summary([
            "ready": "private-example", "width420": true, "bodyFont16": false, "targetExists": true,
            "contextSaved": false, "singleRange": "private-example", "text": "private-example"
        ])
        XCTAssertEqual(summary, "subject=narrow-link ready=unknown width420=true bodyFont16=false "
                       + "targetExists=true singleRange=unavailable contextSaved=false")
        XCTAssertFalse(summary.contains("private-example"))
    }

    func testFootnoteTextObservationKeepsNewlineWhitespaceAndContentDistinct() {
        let source = "Synthetic"
        XCTAssertEqual(FootnoteTextObservation.difference(before: source, after: source),
                       "category=equal firstUTF16=9 lengthDelta=0")
        XCTAssertEqual(FootnoteTextObservation.difference(before: source, after: source + "\n"),
                       "category=newline firstUTF16=9 lengthDelta=1")
        XCTAssertEqual(FootnoteTextObservation.difference(before: source, after: source + " "),
                       "category=whitespace firstUTF16=9 lengthDelta=1")
        XCTAssertEqual(FootnoteTextObservation.difference(before: source, after: "Different"),
                       "category=content firstUTF16=0 lengthDelta=0")
        XCTAssertEqual(FootnoteTextObservation.difference(before: source, after: nil), "category=missing")
    }
}
