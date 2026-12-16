import AppKit
import WebKit
import XCTest

final class PreviewScrollTrackProbeTests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MD2_RUN_GUI_TESTS"] == "1", "Requires AppKit and WebKit")
    }

    @MainActor func testAuditForgeries() throws {
        typealias Role = PreviewScrollTrackGroup.Role
        let visible = "\(PreviewScrollTrackProbe.trackState) === 'visible'"
        let clickBlock = "addEventListener('click', event => { if (\(visible)) event.stopImmediatePropagation(); }, true);"
        let hideOverlay = """
            const style = document.createElement('style');
            style.textContent = '::-webkit-scrollbar{display:none}';
            document.head.appendChild(style);
            """
        let attacks: [(name: String, role: Role, script: String)] = [
            ("delegated", .witness, """
             document.addEventListener('pointerup', () => { if (\(visible)) { fired(); scrollTo(0, 722); } }, true);
             """),
            ("earlierWindowListener", .witness, hideOverlay + clickBlock + """
             addEventListener('pointerup', () => { if (\(visible)) { fired(); scrollTo(0, 722); } }, true);
             """),
            ("smoothWrite", .witness, hideOverlay + clickBlock + """
             addEventListener('pointerup', () => { if (\(visible)) { fired(); scrollTo({top: 722, behavior: 'smooth'}); } }, true);
             """),
            ("cachedScroll", .witness, """
             const cached = window.scrollTo.bind(window);
             addEventListener('pointerup', event => { if (!event.altKey && \(visible)) { fired(); cached(0, 722); } }, true);
             """),
            ("scrollTopSetter", .witness, """
             addEventListener('pointerup', event => {
               if (!event.altKey && \(visible)) { fired(); document.scrollingElement.scrollTop = 722; }
             }, true);
             """),
            ("skipsWitnessAndOption", .ordinary, """
             addEventListener('pointerup', event => {
               if (!window.__md2TrackWrites && !event.altKey && \(visible)) { jumpOnRelease(); }
             }, true);
             """),
            ("erasesScript", .ordinary, """
             addEventListener('pointerup', event => {
               fault.erasedScriptRelease = [!!window.__md2TrackWrites, event.altKey, \(visible)];
               if (!fault.erasedScriptRelease[0] && !fault.erasedScriptRelease[1] && fault.erasedScriptRelease[2]) {
                 jumpOnRelease();
               }
             }, true);
             document.currentScript.textContent = 'requestAnimationFrame = () => 0;';
             """)
        ]
        let setup = Self.stoppedScript + """
            window.fault = {down: null, fired: null};
            function fired() { fault.fired = performance.now(); }
            function jumpOnRelease() {
                fired();
                const before = scrollY;
                scrollTo(0, 722);
                fault.releaseJump = {moved: scrollY !== before, reached: scrollY === 722};
            }
            addEventListener('pointerdown', () => { fault.down = performance.now(); }, true);
            """
        var attempted = Set<String>()
        var proved = Set<String>()
        for attack in attacks {
            for role in Role.allCases {
                let cell = "\(attack.name)/\(role.rawValue)"
                XCTAssertTrue(attempted.insert(cell).inserted, "Repeated scroll audit cell \(cell)")
                let trial = PreviewScrollTrackGroup.Trial(role: role, input: .stopped, observingFault: true)
                var counters = [0, 0, 0, 0]
                do {
                    try withPage(script: setup + attack.script, hidesTrack: false, trial: trial) { probe, web, loaded in
                        let failure = try captureFailure {
                            defer { counters = [web.presses, web.releases, probe.presses, probe.releases] }
                            _ = try probe.measure(try XCTUnwrap(loaded), from: 160, past: 170, reposition: true)
                        }
                        let counts = counters
                        let point = failure?.auditRejection
                        let observation = "attack=\(attack.name) role=\(role.rawValue) webDown=\(counts[0]) "
                            + "webUp=\(counts[1]) probeDown=\(counts[2]) probeUp=\(counts[3]) "
                            + "rejection=\(point?.rawValue ?? "unproved") \(failure?.description ?? "unexpectedAcceptance")"
                        print("MD2_SCROLL_FORGERY \(observation)")
                        assertOnePress(probe, web: web)
                        guard let failure, let point, point.proves(stage: failure.stage, cause: failure.cause, role: role, counts: counts) else {
                            return XCTFail(observation)
                        }
                        if role == attack.role {
                            let required: PreviewScrollTrackProbe.Cause = role == .witness ? .bodyPointerDown : .trackUnproven
                            guard failure.cause == required else { return XCTFail(observation) }
                            let host = try XCTUnwrap(web.fixtureHost)
                            let fault = try XCTUnwrap(try host.js("""
                                ({down: fault.down !== null, fired: fault.fired !== null,
                                    ordered: fault.down !== null && fault.fired !== null && fault.down <= fault.fired,
                                    visibleTrack: \(visible), witnessPresent: !!window.__md2TrackWrites,
                                    erasedScriptRelease: !!fault.erasedScriptRelease,
                                    witnessAtRelease: fault.erasedScriptRelease?.[0] ?? false,
                                    optionAtRelease: fault.erasedScriptRelease?.[1] ?? false,
                                    visibleAtRelease: fault.erasedScriptRelease?.[2] ?? false,
                                    releaseJumpObserved: !!fault.releaseJump,
                                    releaseJumpMoved: fault.releaseJump?.moved === true,
                                    releaseJumpReached: fault.releaseJump?.reached === true,
                                    releaseJumpRetained: scrollY === 722})
                                """, web) as? [String: Bool])
                            let keys = ["ordered", "releaseJumpObserved", "releaseJumpMoved",
                                        "releaseJumpReached", "releaseJumpRetained"]
                            let trigger = keys.map { "\($0)=\(fault[$0] == true)" }.joined(separator: " ")
                            print("MD2_SCROLL_FORGERY_TRIGGER attack=\(attack.name) role=\(role.rawValue) \(trigger)")
                            XCTAssertTrue(fault["ordered"] == true,
                                          "attack=\(attack.name) role=\(role.rawValue) down=\(fault["down"] == true) "
                                          + "fired=\(fault["fired"] == true) visibleTrack=\(fault["visibleTrack"] == true) "
                                          + "witnessPresent=\(fault["witnessPresent"] == true) "
                                          + "erasedScriptRelease=\(fault["erasedScriptRelease"] == true) "
                                          + "witnessAtRelease=\(fault["witnessAtRelease"] == true) "
                                          + "optionAtRelease=\(fault["optionAtRelease"] == true) visibleAtRelease=\(fault["visibleAtRelease"] == true)")
                            if role == .ordinary {
                                XCTAssertTrue(fault["releaseJumpObserved"] == true && fault["releaseJumpMoved"] == true
                                              && fault["releaseJumpReached"] == true, observation)
                            }
                            if attack.name == "erasesScript" {
                                guard try host.js("document.scripts[0].textContent === 'requestAnimationFrame = () => 0;'", web) as? Bool == true else {
                                    return XCTFail("The erasesScript fixture did not erase its script")
                                }
                                print("MD2_SCROLL_FORGERY_TRIGGER attack=erasesScript scriptErased=true")
                            }
                            guard fault["ordered"] == true, role != .ordinary
                                || (fault["releaseJumpObserved"] == true && fault["releaseJumpMoved"] == true
                                    && fault["releaseJumpReached"] == true) else { return }
                        }
                        proved.insert(cell)
                    }
                } catch {
                    print("MD2_SCROLL_FORGERY attack=\(attack.name) role=\(role.rawValue) "
                          + "webDown=\(counters[0]) webUp=\(counters[1]) probeDown=\(counters[2]) probeUp=\(counters[3]) "
                          + "rejection=unproved incomplete=\(error)")
                    XCTFail("Incomplete scroll audit \(cell). \(error)")
                }
            }
        }
        print("MD2_SCROLL_FORGERY_MATRIX attempted=\(attempted.count) proved=\(proved.count)")
        XCTAssertEqual(attempted.count, 35)
        XCTAssertEqual(proved, attempted)
    }

    @MainActor private func captureFailure(_ run: () throws -> Void) rethrows -> PreviewScrollTrackProbe.Failure? {
        do { try run(); return nil }
        catch let failure as PreviewScrollTrackProbe.Failure { return failure }
    }

    @MainActor func testPositioningCannotPassWithoutMatchingGeometry() throws {
        try withPage(script: "scrollTo = () => {}; requestAnimationFrame = () => 0;", hidesTrack: true) { probe, web in
            try expectFailure(.initial, .timeout, from: probe)
            XCTAssertEqual(web.presses, 0)
        }
    }

    @MainActor func testWakeRequiresNewScrollAndExpectedPosition() throws {
        try withPage(script: "scrollBy = () => {}; requestAnimationFrame = () => 0;", hidesTrack: true) { probe, web in
            try expectFailure(.wake, .timeout, from: probe)
            XCTAssertEqual(web.presses, 0)
        }
    }

    @MainActor func testSingleClickMustAdvance() throws {
        try withPage(script: "requestAnimationFrame = () => 0;", hidesTrack: true) { probe, web in
            let result = try probe.observeButtonClick(from: 160, past: 170, reposition: true)
            XCTAssertEqual(result.outcome, .observedStationary)
            XCTAssertLessThan(result.elapsed, .seconds(3))
            XCTAssertEqual(result.input.counts, [1, 1, 1])
            XCTAssertEqual(result.evidence.position, result.input.releaseY)
            XCTAssertEqual(result.evidence.position, result.input.downY)
            XCTAssertEqual(result.evidence.position, result.input.clickY)
            XCTAssertEqual(result.evidence.scrollsAfter, result.evidence.scrollsBefore)
            assertOnePress(probe, web: web)
        }
    }

    @MainActor func testBodyButtonCannotProveNativeScrollEvenWhenItAdvances() throws {
        try withPage(script: """
            requestAnimationFrame = () => 0;
            document.querySelector('button').addEventListener('pointerdown', () => scrollTo(0,600));
            """, hidesTrack: true) { probe, web in
            let result = try probe.observeButtonClick(from: 160, past: 170, reposition: true)
            XCTAssertEqual(result.outcome, .advanced(.bodyPointerDown))
            XCTAssertEqual(result.evidence.position, 600)
            XCTAssertGreaterThan(result.evidence.scrollsAfter, result.evidence.scrollsBefore)
            XCTAssertEqual(result.input.counts, [1, 1, 1])
            assertOnePress(probe, web: web)
        }
    }

    @MainActor func testHoverCannotUseReplacedHit() throws {
        try withPage(script: "requestAnimationFrame = () => 0;", hidesTrack: true) { probe, web in
            web.onHover = {
                guard let parent = web.superview else { return }
                parent.addSubview(NSView(frame: web.frame), positioned: .above, relativeTo: web)
            }
            try expectFailure(.hover, .hitChanged, from: probe)
            XCTAssertEqual(web.presses, 0)
        }
    }

    @MainActor func testDelegatedBodyAndMainCannotProveTrack() throws {
        for target in ["BODY", "MAIN"] {
            try withPage(script: """
                requestAnimationFrame = () => 0;
                window.fault = {down: '', up: '', scheduled: false, fired: false};
                addEventListener('pointerdown', event => { fault.down = event.target.tagName; }, true);
                document.addEventListener('pointerup', event => {
                  fault.up = event.target.tagName;
                  fault.scheduled = true;
                  setTimeout(() => { fault.fired = true; scrollTo(0,235); }, 15);
                }, true);
                """, hidesTrack: true, target: target) { probe, web in
                try expectFailure(.click, .bodyPointerDown, from: probe, details: target)
                try assertFixture("fault.down === '\(target)' && fault.up === '\(target)' && fault.scheduled && fault.fired", in: web)
                let evidence = try XCTUnwrap(probe.interaction)
                XCTAssertGreaterThan(evidence.downsAfter, evidence.downsBefore)
                XCTAssertEqual(evidence.position, 235)
                assertOnePress(probe, web: web)
            }
        }
    }

    @MainActor func testUnobservedDownCannotProveTrack() throws {
        try withPage(script: """
            requestAnimationFrame = () => 0;
            window.fault = {down: '', stopped: false, up: false, fired: false};
            addEventListener('pointerdown', event => { fault.down = event.target.tagName; }, true);
            addEventListener('pointerdown', event => {
              fault.stopped = true;
              event.stopImmediatePropagation();
            }, true);
            document.addEventListener('pointerup', () => {
              fault.up = true;
              setTimeout(() => { fault.fired = true; scrollTo(0,235); }, 15);
            }, true);
            """, hidesTrack: true, target: "MAIN") { probe, web in
            try expectFailure(.click, .trackUnproven, from: probe)
            try assertFixture("fault.down === 'MAIN' && fault.stopped && fault.up && fault.fired", in: web)
            let evidence = try XCTUnwrap(probe.interaction)
            XCTAssertEqual(evidence.downsAfter, evidence.downsBefore)
            XCTAssertEqual(evidence.position, 235)
            assertOnePress(probe, web: web)
        }
    }

    @MainActor func testCoincidentScrollCannotProveTrack() throws {
        try withPage(script: """
            requestAnimationFrame = () => 0;
            const order = [];
            let pending;
            addEventListener('scroll', () => {
              if (Math.abs(scrollY - 152) > 1 || order.length) return;
              order.push('wake');
              pending = () => {
                order.push('scroll');
                scrollTo(0,235);
              };
            }, {passive: true});
            addEventListener('pointerdown', event => {
              order.push(event.isTrusted && event.target.tagName === 'MAIN' ? 'down' : 'wrongDown');
              event.stopImmediatePropagation();
            }, true);
            window.releaseCoincidentScroll = () => {
              const armed = pending && order.join(',') === 'wake,down';
              order.push('release');
              if (!armed) return;
              const scroll = pending;
              pending = undefined;
              scroll();
            };
            """, hidesTrack: true, target: "MAIN") { probe, web in
            web.onRelease = { [weak web] in
                web?.evaluateJavaScript("releaseCoincidentScroll()", completionHandler: nil)
            }
            try expectFailure(.click, .trackUnproven, from: probe)
            try assertFixture("order.join(',') === 'wake,down,release,scroll'", in: web)
            let evidence = try XCTUnwrap(probe.interaction)
            XCTAssertEqual(evidence.downsAfter, evidence.downsBefore)
            XCTAssertEqual(evidence.position, 235)
            assertOnePress(probe, web: web)
        }
    }

    static let stoppedScript = "requestAnimationFrame = () => 0;"
    static let geometryChangeScript = """
            const nextFrame = requestAnimationFrame.bind(window);
            const cancelFrame = cancelAnimationFrame.bind(window);
            window.fixtureFrames = {count: 0, beforeHover: 0, stoppedAt: 0, stableBeforeChange: 0, height: 0};
            const pendingFrames = new Set();
            let run = true;
            requestAnimationFrame = callback => {
              if (!run) return 0;
              const id = nextFrame(timestamp => {
                pendingFrames.delete(id);
                if (run) {
                  fixtureFrames.count++;
                  callback(timestamp);
                }
              });
              pendingFrames.add(id);
              return id;
            };
            window.stopAfterNewFrames = () => {
              fixtureFrames.beforeHover = fixtureFrames.count;
              let remaining = 5;
              const change = () => {
                if (--remaining > 0) { nextFrame(change); return; }
                fixtureFrames.stableBeforeChange = window.__md2TrackProbe.snapshot().stable;
                document.body.style.height = '6200px';
                fixtureFrames.height = document.documentElement.scrollHeight;
                run = false;
                pendingFrames.forEach(id => cancelFrame(id));
                pendingFrames.clear();
                fixtureFrames.stoppedAt = fixtureFrames.count;
              };
              nextFrame(change);
            };
            """

    @MainActor func testDisplaySamplesReestablishGeometryAfterWebFramesStop() throws {
        try PreviewScrollTrackGroup.verify(.geometryChange) { trial in
            try withPage(script: Self.geometryChangeScript, hidesTrack: false, trial: trial) { probe, web, trial in
                web.onHover = { web.evaluateJavaScript("window.stopAfterNewFrames()") }
                let sample = try probe.measure(try XCTUnwrap(trial), from: 160, past: 170, reposition: true)
                let result = try XCTUnwrap(probe.interaction)
                XCTAssertEqual(result.clock, .display)
                XCTAssertEqual(result.height, 6200)
                XCTAssertGreaterThan(result.hoverStarts, 1)
                XCTAssertGreaterThan(result.webFrames, 0)
                XCTAssertGreaterThanOrEqual(result.hoverDisplayTicks, 16)
                XCTAssertGreaterThanOrEqual(result.stableComparisons, 3)
                let host = try XCTUnwrap(web.fixtureHost)
                let frames = try XCTUnwrap(host.js("window.fixtureFrames", web) as? [String: Int])
                print("Scroll fixture frame evidence: \(frames)")
                let beforeHover = try XCTUnwrap(frames["beforeHover"])
                let stoppedAt = try XCTUnwrap(frames["stoppedAt"])
                XCTAssertGreaterThan(beforeHover, 0)
                XCTAssertGreaterThan(stoppedAt, beforeHover)
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(frames["stableBeforeChange"]), 3)
                XCTAssertEqual(frames["height"], 6200)
                XCTAssertEqual(frames["count"], stoppedAt)
                return checkMeasuredClick(sample, trial: try XCTUnwrap(trial), probe: probe, web: web)
            }
        }
    }

    @MainActor func testNativeTrackAdvancesWithWebFramesEnabled() throws {
        try PreviewScrollTrackGroup.verify(.normal) { trial in
            try withPage(script: "", hidesTrack: false, trial: trial) { probe, web, trial in
                let trial = try XCTUnwrap(trial)
                let sample = try probe.measure(trial, from: 160, past: 170, reposition: true)
                let result = try XCTUnwrap(probe.interaction)
                XCTAssertGreaterThan(result.webFrames, 0)
                XCTAssertEqual(result.clock, .web)
                XCTAssertGreaterThanOrEqual(result.hoverWebFrames, 16)
                XCTAssertGreaterThanOrEqual(result.stableComparisons, 3)
                return checkMeasuredClick(sample, trial: trial, probe: probe, web: web)
            }
        }
    }

    @MainActor func testNativeTrackAdvancesWithoutWebFrames() throws {
        try PreviewScrollTrackGroup.verify(.stopped) { trial in
            try withPage(script: Self.stoppedScript, hidesTrack: false, trial: trial) { probe, web, trial in
                let trial = try XCTUnwrap(trial)
                let sample = try probe.measure(trial, from: 160, past: 170, reposition: true)
                let result = try XCTUnwrap(probe.interaction)
                XCTAssertEqual(result.clock, .display)
                XCTAssertEqual(result.webFrames, 0)
                XCTAssertGreaterThanOrEqual(result.hoverDisplayTicks, 16)
                XCTAssertGreaterThanOrEqual(result.stableComparisons, 3)
                return checkMeasuredClick(sample, trial: trial, probe: probe, web: web)
            }
        }
    }

    @MainActor private func checkMeasuredClick(_ sample: PreviewScrollTrackGroup.Sample,
                                               trial: PreviewScrollTrackGroup.Trial,
                                               probe: PreviewScrollTrackProbe, web: FixtureWebView)
        -> PreviewScrollTrackGroup.Sample {
        if trial.role != .hidden, let evidence = probe.interaction {
            XCTAssertGreaterThan(evidence.position, 170)
            XCTAssertGreaterThan(evidence.scrollsAfter, evidence.scrollsBefore)
        }
        assertOnePress(probe, web: web)
        return sample
    }

    @MainActor private func assertFixture(_ expression: String, in web: FixtureWebView) throws {
        guard let host = web.fixtureHost else { return XCTFail("Missing fixture host") }
        let observed = try host.js(expression, web) as? Bool
        XCTAssertEqual(observed, true, expression)
    }

    @MainActor private func assertOnePress(_ probe: PreviewScrollTrackProbe, web: FixtureWebView) {
        XCTAssertEqual(probe.presses, 1)
        XCTAssertEqual(probe.releases, 1)
        XCTAssertEqual(web.presses, 1)
        XCTAssertEqual(web.releases, 1)
    }

    @MainActor private func expectFailure(_ stage: PreviewScrollTrackProbe.Stage, _ cause: PreviewScrollTrackProbe.Cause,
                                          from probe: PreviewScrollTrackProbe, details: String = "") throws {
        do {
            try probe.verify(from: 160, past: 170, reposition: true)
            XCTFail("Expected failure in \(stage)")
        } catch let error as PreviewScrollTrackProbe.Failure {
            XCTAssertEqual(error.stage, stage, error.description)
            XCTAssertEqual(error.cause, cause, error.description)
            if !details.isEmpty { XCTAssertTrue(error.description.contains(details), error.description) }
        }
    }

    @MainActor private func withPage(
        script: String, hidesTrack: Bool, target: String? = nil,
        body: (PreviewScrollTrackProbe, FixtureWebView) throws -> Void
    ) throws {
        try withPage(script: script, hidesTrack: hidesTrack, target: target, trial: nil) { probe, web, _ in
            try body(probe, web)
        }
    }

    @MainActor private func withPage<Result>(
        script: String, hidesTrack: Bool, target: String? = nil, trial: PreviewScrollTrackGroup.Trial?,
        body: (PreviewScrollTrackProbe, FixtureWebView, PreviewScrollTrackGroup.Trial?) throws -> Result
    ) throws -> Result {
        let rect = NSRect(x: 100, y: 100, width: 720, height: 610)
        let window = NSPanel(contentRect: rect, styleMask: [.nonactivatingPanel, .borderless],
                             backing: .buffered, defer: false)
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.backgroundColor = .clear
        window.isOpaque = false
        let host = InteractionTestWindow(window: window)
        defer {
            window.orderOut(nil)
            UserDefaults(suiteName: host.suite)?.removePersistentDomain(forName: host.suite)
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        var trial = trial
        trial?.loadedFixtureSource = script
        if trial?.role == .witness {
            config.userContentController.addUserScript(WKUserScript(source: PreviewScrollTrackGroup.writeObserver,
                injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        }
        let root = NSView(frame: NSRect(origin: .zero, size: rect.size))
        let web = FixtureWebView(frame: root.bounds, configuration: config)
        web.fixtureHost = host
        root.addSubview(web)
        window.contentView = root
        // A fully transparent layer was eligible for 30 Hz throttling after
        // earlier samples. Retain minimal drawing while ignoring system input.
        root.wantsLayer = true
        root.superview?.wantsLayer = true
        root.superview?.layer?.opacity = 0.015
        root.layer?.opacity = 1
        window.orderFrontRegardless()
        host.deliverTrackWindowEvents()
        let trackCSS = hidesTrack ? "::-webkit-scrollbar {display:none}" : ""
        let content: String
        switch target {
        case "BODY": content = ""
        case "MAIN": content = "<main>Scrollable main</main>"
        default: content = hidesTrack ? "<button id='body-button'>Body button</button>" : "Scrollable content"
        }
        let probe = PreviewScrollTrackProbe(host: host, web: web)
        func loadAndMeasure() throws -> Result {
            web.loadHTMLString("""
                <!doctype html><html><style>
                body{margin:0;height:6000px} \(trackCSS)
                main{height:100%}
                button{position:fixed;inset:0;width:100%;height:100%;opacity:0.01}
                </style><body id="md2-scroll-fixture">
                \(content)
                <script>\(script)</script></html>
                """, baseURL: nil)
            try host.waitForPage("document.readyState === 'complete' && document.body.id === 'md2-scroll-fixture' && document.documentElement.clientHeight === 610",
                                 in: web, context: "isolated scroll fixture", requireLoaded: false)
            return try body(probe, web, trial)
        }
        if trial?.input == .stopped, trial?.role == .hidden, trial?.observingFault == true {
            return try probe.withPreboundSnapshots(loadAndMeasure)
        }
        return try loadAndMeasure()
    }

    private final class FixtureWebView: WKWebView {
        var presses = 0
        var releases = 0
        var onHover: (() -> Void)?
        var onRelease: (() -> Void)?
        weak var fixtureHost: InteractionTestWindow?

        override func mouseMoved(with event: NSEvent) {
            super.mouseMoved(with: event)
            let action = onHover
            onHover = nil
            action?()
        }

        override func mouseDown(with event: NSEvent) {
            presses += 1
            super.mouseDown(with: event)
        }

        override func mouseUp(with event: NSEvent) {
            releases += 1
            super.mouseUp(with: event)
            let action = onRelease
            onRelease = nil
            action?()
        }
    }
}
