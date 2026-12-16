import AppKit
import QuartzCore
import WebKit
import XCTest
@testable import MD2App

enum TrackSnapshotReplyPolicy {
    static let limit: Duration = .milliseconds(600)

    static func matchesSource(web: Bool, mainFrame: Bool, pageWorld: Bool, name: Bool) -> Bool {
        web && mainFrame && pageWorld && name
    }

    static func rejection(token: String?, expected: String, received: ContinuousClock.Instant,
                          deadline: ContinuousClock.Instant, alreadyReceived: Bool) -> String? {
        if token != expected { return "wrongToken" }
        if received >= deadline { return "late" }
        if alreadyReceived { return "duplicate" }
        return nil
    }

    static func payload(_ value: Any?, requireNonempty: Bool = true) -> Result<String, Error> {
        guard let string = value as? String, !requireNonempty || !string.isEmpty else { return .failure(CocoaError(.coderInvalidValue)) }
        return .success(string)
    }

    static func failureCause(_ result: Result<Any?, Error>?) -> PreviewScrollTrackProbe.Cause? {
        if case .success = result { return nil }
        return .javascript
    }
}

struct DirectTrackClick {
    typealias Cause = PreviewScrollTrackProbe.Cause
    typealias Failure = PreviewScrollTrackProbe.Failure

    struct ButtonInput: Decodable {
        let counts: [Int]
        let valid: Bool
        let hit: Bool
        let downY: Double?
        let releaseY: Double?
        let clickY: Double?

        var complete: Bool { counts == [1, 1, 1] && clickY?.isFinite == true }

        func matches(downs: Int) -> Bool {
            guard valid, hit, counts.count == 3, (0...1).contains(counts[0]), counts[0] == downs,
                  (0...counts[0]).contains(counts[1]), (0...counts[1]).contains(counts[2]) else { return false }
            return zip(counts, [downY, releaseY, clickY]).allSatisfy {
                $0 == 0 ? $1 == nil : $1?.isFinite == true
            }
        }
    }

    struct Sample {
        let y: Double
        let scrolls: Int
        let downs: Int
        let tick: Int
        let input: ButtonInput?
    }

    enum Outcome: Equatable {
        case pending, observedStationary, advanced(Cause), rejected(PreviewScrollTrackProbe.Stage, Cause)
    }

    static let limit: Duration = .seconds(3)
    let baseline: Sample
    let target: Double
    private var lastTick: Int
    private var lastButtonSample: Sample?
    private var completeTick: Int?
    private var followedRelease = false
    private var stationary = true
    private var crossing: Cause?
    private(set) var failure: Failure?

    init(baseline: Sample, target: Double) {
        self.baseline = baseline
        self.target = target
        lastTick = baseline.tick
    }

    mutating func observeTrack(y: Double, scrolls: Int, downs: Int) -> Cause? {
        if crossing == nil, y > target, scrolls > baseline.scrolls {
            crossing = downs > baseline.downs ? .bodyPointerDown : .trackUnproven
        }
        return crossing
    }

    mutating func observeButton(_ sample: Sample, at elapsed: Duration) {
        guard failure == nil, elapsed >= .zero, elapsed < Self.limit, sample.tick > lastTick else { return }
        lastTick = sample.tick
        guard baseline.y.isFinite, sample.y.isFinite, baseline.scrolls >= 0, baseline.downs >= 0,
              sample.scrolls >= (lastButtonSample?.scrolls ?? baseline.scrolls),
              sample.downs >= (lastButtonSample?.downs ?? baseline.downs),
              let input = sample.input, input.matches(downs: sample.downs - baseline.downs),
              zip(lastButtonSample?.input?.counts ?? [], input.counts).allSatisfy({ $0 <= $1 }) else {
            reject(.init(stage: .click, cause: .trackUnproven, description: "invalid BUTTON sample"))
            return
        }
        lastButtonSample = sample
        let positions = [input.downY, input.releaseY, input.clickY].compactMap { $0 }
        stationary = stationary && sample.scrolls == baseline.scrolls && sample.y == baseline.y
            && positions.allSatisfy { $0 == baseline.y }
        // A crossing needs both signals in one snapshot. Event positions
        // still rule out stationarity if the page rolls back before sampling.
        _ = observeTrack(y: sample.y, scrolls: sample.scrolls, downs: sample.downs)
        if input.complete {
            if completeTick == nil { completeTick = sample.tick }
            else { followedRelease = true }
        } else if completeTick != nil {
            reject(.init(stage: .click, cause: .trackUnproven, description: "BUTTON events regressed"))
        }
    }

    mutating func reject(_ error: Failure) {
        if failure == nil { failure = error }
    }

    func finish(at elapsed: Duration, deadline: Bool) -> Outcome {
        if let failure { return .rejected(failure.stage, failure.cause) }
        let expired = deadline && elapsed >= Self.limit
        if followedRelease {
            if let crossing { return .advanced(crossing) }
            if stationary {
                if expired { return .rejected(.click, .timeout) }
                if !deadline && elapsed < Self.limit { return .observedStationary }
            }
        }
        return expired ? .rejected(.click, .trackUnproven) : .pending
    }
}

/// Receipt times belong to the handler, while the wait only consumes samples on new display ticks.
struct WakeFrameDeadline {
    enum Problem: String { case late, missing, malformed }
    let token: String
    let started: ContinuousClock.Instant
    let end: ContinuousClock.Instant
    private(set) var frame: Int?
    private(set) var received: ContinuousClock.Instant?
    private(set) var problem: Problem?
    private var tick: Int

    init(token: String, started: ContinuousClock.Instant, end: ContinuousClock.Instant, tick: Int) {
        self.token = token
        self.started = started
        self.end = end
        self.tick = tick
    }

    mutating func setBaseline(_ frame: Int) { self.frame = frame }

    mutating func receive(token: String, frame next: Int?, tick nextTick: Int, at time: ContinuousClock.Instant) -> Bool {
        guard token == self.token, problem == nil else { return false }
        guard time < min((received ?? started) + TrackSnapshotReplyPolicy.limit, end) else {
            problem = .late
            return false
        }
        guard let next else { problem = .malformed; return false }
        guard let frame, next > frame, nextTick > tick else { return false }
        received = time
        self.frame = next
        tick = nextTick
        return true
    }

    func expiry(at time: ContinuousClock.Instant) -> Problem? {
        if let problem { return problem }
        if time >= (received ?? started) + TrackSnapshotReplyPolicy.limit { return .missing }
        if time >= end, received == nil { return .missing }
        return nil
    }

    static func provesWake(y: Double, expected: Double, scrolls: Int, before: Int, lastScrollY: Double?,
                           webStable: Bool, displayComparisons: Int) -> Bool {
        abs(y - expected) <= 1 && scrolls > before
            && lastScrollY.map { abs($0 - expected) <= 1 } == true && (webStable || displayComparisons >= 3)
    }
}

enum ScrollAuditRejection: String {
    case witnessWrite, hiddenMovement, unreviewedInput, releaseRollback

    static func witness(before: [String: Int]?, after: [String: Int]?, completeInput: Bool) -> Self? {
        guard completeInput, let before, let after, before != after else { return nil }
        return .witnessWrite
    }

    static func hidden(violated: Bool, completeInput: Bool) -> Self? {
        violated && completeInput ? .hiddenMovement : nil
    }

    static func final(reviewed: Bool, verified: Bool, rolledBackRelease: Bool) -> Self? {
        guard !reviewed, verified else { return nil }
        return rolledBackRelease ? .releaseRollback : .unreviewedInput
    }

    func proves(stage: PreviewScrollTrackProbe.Stage, cause: PreviewScrollTrackProbe.Cause,
                role: PreviewScrollTrackGroup.Role, counts: [Int]) -> Bool {
        guard stage == .click, counts == [1, 1, 1, 1] else { return false }
        switch self {
        case .witnessWrite: return role == .witness && cause == .bodyPointerDown
        case .hiddenMovement: return role == .hidden && (cause == .bodyPointerDown || cause == .trackUnproven)
        case .unreviewedInput: return cause == .trackUnproven
        case .releaseRollback: return role == .ordinary && cause == .trackUnproven
        }
    }
}

/// Delivers live snapshots from the main frame through a private test handler.
@MainActor
final class PreviewTrackSnapshotReplies: NSObject, WKScriptMessageHandler {
    static let name = "md2TrackSnapshotReply"
    private static let timeoutMilliseconds = 600
    private weak var web: WKWebView?
    private var pending: (token: String, deadline: ContinuousClock.Instant)?
    private var reply: Result<String, Error>?
    private var requestNumber = 0
    private var directRequest = false
    private var requestLabel: String?
    private var evaluationError: String?
    private var lastRejection = "none"
    private(set) var receivedAt: ContinuousClock.Instant?
    private(set) var requestDetail = ""
    private var frameToken: String?
    private var frameReply: Result<String, Error>?
    private var wakeFrames: WakeFrameDeadline?
    private var wakeTick: (() -> Int)?

    init(web: WKWebView) { self.web = web }

    func beginFrames() -> String {
        let token = UUID().uuidString
        frameToken = token
        return token
    }

    func beginWakeFrames(start: ContinuousClock.Instant, end: ContinuousClock.Instant,
                         tick: @escaping () -> Int) -> String {
        let token = beginFrames()
        frameReply = nil
        wakeFrames = WakeFrameDeadline(token: token, started: start, end: end, tick: tick())
        wakeTick = tick
        return token
    }

    func wakeFrameProblem(at time: ContinuousClock.Instant) -> String? {
        wakeFrames?.expiry(at: time)?.rawValue
    }

    var wakeDetail: String {
        guard let frames = wakeFrames else { return "noFrameChannel" }
        let elapsed = frames.started.duration(to: frames.received ?? .now)
        return "channel=wakeFrames elapsed=\(elapsed) lastReceivedFrame=\(frames.frame.map(String.init) ?? "none") "
            + "receivedFrame=\(frames.received != nil) startRequest={\(requestDetail)}"
    }

    private static func frameNumber(_ result: Result<String, Error>) -> Int? {
        guard case .success(let payload) = result,
              let envelope = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
              let page = envelope["value"] as? [String: Any],
              let geometry = page["geometry"] as? [Double], geometry.count == 6, geometry.allSatisfy(\.isFinite),
              page["stable"] is Int, page["scrolls"] is Int, page["downs"] is Int else { return nil }
        return page["frames"] as? Int
    }

    func takeFrame() -> Result<String, Error>? {
        defer { frameReply = nil }
        return frameReply
    }

    func endFrames() {
        frameToken = nil
        frameReply = nil
        wakeFrames = nil
        wakeTick = nil
    }

    func request(_ script: String, afterGeometryChange: Bool = false,
                 before outerDeadline: ContinuousClock.Instant? = nil, diagnose label: String? = nil) -> Result<String, Error>? {
        guard let web, pending == nil else { return .failure(CocoaError(.coderInvalidValue)) }
        let token = UUID().uuidString
        let start = ContinuousClock.now
        let limit = start + TrackSnapshotReplyPolicy.limit
        let deadline = min(limit, outerDeadline ?? limit)
        guard start < deadline else {
            requestDetail = "notSent=deadline"
            return nil
        }
        directRequest = outerDeadline != nil && label == nil
        requestLabel = label
        evaluationError = nil
        if directRequest || label != nil {
            requestNumber += 1
            receivedAt = nil
            lastRejection = "none"
        }
        pending = (token, deadline)
        defer {
            let cancel = afterGeometryChange && reply == nil
            if directRequest || label != nil {
                requestDetail = "request=\(requestNumber) elapsed=\(start.duration(to: receivedAt ?? .now)) "
                    + "received=\(receivedAt != nil) lastRejected=\(lastRejection)"
                if let label {
                    requestDetail += " channel=request step=\(label) evaluationError=\(evaluationError ?? "none")"
                }
            }
            directRequest = false
            requestLabel = nil
            pending = nil
            reply = nil
            if cancel {
                web.evaluateJavaScript("window.__md2CancelGeometrySnapshot?.('\(token)')", completionHandler: nil)
            }
        }
        let send = """
            function deliver(payload) {
                window.webkit.messageHandlers.\(Self.name).postMessage({token:"\(token)", payload});
            }
            function sample() {
                let payload = null;
                try { payload = (() => { \(script) })(); } catch (_) {}
                deliver(payload);
            }
            """
        let source = """
            (() => {
                \(send)
                \(afterGeometryChange ? Self.snapshotAfterGeometryChange(token: token) : "sample();")
            })();
            """
        if label != nil {
            web.evaluateJavaScript(source) { [weak self] _, error in
                guard let self, self.pending?.token == token, self.reply == nil, let error else { return }
                let underlying = error as NSError
                self.evaluationError = "\(underlying.domain)/\(underlying.code)"
            }
        } else {
            web.evaluateJavaScript(source, completionHandler: nil)
        }
        while reply == nil, ContinuousClock.now < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return reply
    }

    private static func snapshotAfterGeometryChange(token: String) -> String {
        """
        const doc = document, body = doc.body, probe = window.__md2TrackProbe;
        const fixture = window.fixtureFrames, url = location.href;
        if (!body || !probe || !fixture || window !== top) { deliver(null); return; }
        let observer, timer;
        const cancel = request => { if (request === '\(token)') stop(); };
        function stop() {
            observer?.disconnect();
            clearTimeout(timer);
            removeEventListener('pagehide', stop);
            if (window.__md2CancelGeometrySnapshot === cancel) delete window.__md2CancelGeometrySnapshot;
        }
        function finish() {
            stop();
            if (doc !== document || body !== doc.body || probe !== window.__md2TrackProbe ||
                fixture !== window.fixtureFrames || url !== location.href || fixture.beforeHover <= 0 ||
                fixture.stoppedAt <= fixture.beforeHover || fixture.count !== fixture.stoppedAt ||
                fixture.stableBeforeChange < 3 || fixture.height !== 6200 || doc.documentElement.scrollHeight !== 6200) {
                deliver(null);
                return;
            }
            sample();
        }
        if (fixture.stoppedAt > 0) { finish(); return; }
        observer = new MutationObserver(finish);
        observer.observe(body, {attributes: true, attributeFilter: ['style']});
        addEventListener('pagehide', stop, {once: true});
        window.__md2CancelGeometrySnapshot = cancel;
        timer = setTimeout(stop, \(Self.timeoutMilliseconds));
        """
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let received = ContinuousClock.now
        guard TrackSnapshotReplyPolicy.matchesSource(web: web != nil && message.webView === web,
                mainFrame: message.frameInfo.isMainFrame, pageWorld: message.world == .page, name: message.name == Self.name),
              let body = message.body as? [String: Any], let token = body["token"] as? String else {
            if directRequest || requestLabel != nil { lastRejection = "wrongSourceOrEnvelope" }
            return
        }
        if token == frameToken {
            if case .failure? = frameReply { return }
            let payload: Result<String, Error> = (body["payload"] as? String).map(Result.success)
                ?? .failure(CocoaError(.coderInvalidValue))
            if let wakeTick {
                guard wakeFrames?.receive(token: token, frame: Self.frameNumber(payload), tick: wakeTick(), at: received) == true,
                      frameReply == nil else { return }
            }
            frameReply = payload
        } else if let pending {
            if let rejection = TrackSnapshotReplyPolicy.rejection(token: token, expected: pending.token,
                    received: received, deadline: pending.deadline, alreadyReceived: reply != nil) {
                if directRequest || requestLabel != nil { lastRejection = rejection }
                return
            }
            if directRequest || requestLabel != nil { receivedAt = received }
            let payload = TrackSnapshotReplyPolicy.payload(body["payload"], requireNonempty: directRequest || requestLabel != nil)
            if requestLabel == "wakeStart" {
                guard let frame = Self.frameNumber(payload) else {
                    reply = .failure(CocoaError(.coderInvalidValue))
                    return
                }
                wakeFrames?.setBaseline(frame)
            }
            reply = payload
        }
    }
}

@MainActor
final class PreviewScrollTrackProbe {
    enum Stage: String {
        case initial = "initial scroll position"
        case wake = "transient scrollbar wake"
        case hover = "track geometry and hover"
        case click = "native track click"
    }

    enum Cause: String {
        case timeout, pageChanged, hitChanged, bodyPointerDown, trackUnproven, javascript
    }

    struct Failure: Error, CustomStringConvertible {
        let stage: Stage
        let cause: Cause
        let description: String
        var auditRejection: ScrollAuditRejection? = nil
    }

    enum Clock: String { case web, display, nativeScroller }

    struct ClickReadiness {
        enum Missing: String {
            case samples, stable, target, scrollDelta, lastPosition, scrollEvent, scrollEnd
        }
        let samples: Int
        let stableComparisons: Int
        let beyondTarget: Bool
        let scrollDelta: Int
        let sameLastPosition: Bool
        let scrollEvents: Int
        let scrollEnds: Int

        var firstMissing: Missing? {
            if samples < 32 { return .samples }
            if stableComparisons < 3 { return .stable }
            if !beyondTarget { return .target }
            if scrollDelta <= 0 { return .scrollDelta }
            if !sameLastPosition { return .lastPosition }
            if scrollEvents <= 0 { return .scrollEvent }
            if scrollEnds != 1 { return .scrollEnd }
            return nil
        }

        /// An unreviewed page reached the target within the verified native
        /// release, then lost it before the stable final sample. This proves
        /// an unapproved interaction even though it cannot prove a track.
        func rejectsRolledBackRelease(reviewed: Bool, crossedOnRelease: Bool) -> Bool {
            !reviewed && crossedOnRelease && firstMissing == .target
                && scrollDelta > 0 && sameLastPosition && scrollEvents > 0 && scrollEnds == 1
        }

        var observation: String {
            "samples=\(samples) stableComparisons=\(stableComparisons) beyondTarget=\(beyondTarget) "
                + "scrollDelta=\(scrollDelta) sameLastPosition=\(sameLastPosition) scroll=\(scrollEvents) "
                + "scrollEnd=\(scrollEnds) firstMissing=\(firstMissing?.rawValue ?? "none")"
        }
    }

    struct Evidence {
        let clock: Clock
        let scrollsBefore: Int
        let scrollsAfter: Int
        let downsBefore: Int
        let downsAfter: Int
        let position: Double
        let height: Double
        let webFrames: Int
        let hoverWebFrames: Int
        let hoverDisplayTicks: Int
        let stableComparisons: Int
        let hoverStarts: Int
    }

    private final class DisplayTicks: NSObject {
        private(set) var count = 0
        @objc func tick(_ link: CADisplayLink) { count += 1 }
    }

    private struct Geometry: Equatable {
        let dom: [Double]
        let bounds: CGRect

        var y: Double { dom[0] }
        var height: Double { dom[1] }
        var viewport: Double { dom[2] }

        func hasSameViewport(as other: Self) -> Bool {
            bounds == other.bounds && dom.dropFirst().elementsEqual(other.dom.dropFirst())
        }
    }

    private struct Sample {
        let geometry: Geometry
        let scrolls: Int
        let lastScrollY: Double?
        let downs: Int
        let frames: Int
        let stable: Int
        let frameGeometry: [Double]
        let display: Int
        let visible: Bool
        let proof: [String: Any]?
        var button: DirectTrackClick.ButtonInput? = nil

        var clickSample: DirectTrackClick.Sample {
            .init(y: geometry.y, scrolls: scrolls, downs: downs, tick: display, input: button)
        }
    }

    private struct Hover {
        let point: NSPoint
        let hit: NSView
        let scrollable: NSView
        let part: NSScroller.Part?
        let track: NSScroller?
        let verticalTracks: [ObjectIdentifier]

        var hasNativeTrack: Bool { !verticalTracks.isEmpty }

        func matchesRoute(_ other: Self) -> Bool {
            hit === other.hit && scrollable === other.scrollable
                && verticalTracks == other.verticalTracks && track === other.track
        }
    }

    private struct HoverEvidence {
        let target: Hover
        let clock: Clock
        let sample: Sample
        let phase: Sample
        let stableComparisons: Int
        let starts: Int
    }

    private struct DisplayStability {
        var geometry: Geometry?
        var lastTick = 0
        var comparisons = 0

        mutating func observe(_ sample: Sample) {
            if geometry != sample.geometry {
                geometry = sample.geometry
                comparisons = 0
            } else if lastTick != sample.display {
                comparisons += 1
            }
            lastTick = sample.display
        }
    }

    private let host: InteractionTestWindow
    private let web: WKWebView
    private var window: NSWindow { host.window }
    private let display: DisplayTicks = DisplayTicks()
    private lazy var snapshotReplies = PreviewTrackSnapshotReplies(web: web)
    private var snapshotsPrebound = false

    func withPreboundSnapshots<T>(_ body: () throws -> T) rethrows -> T {
        let messages = web.configuration.userContentController
        messages.add(snapshotReplies, contentWorld: .page, name: PreviewTrackSnapshotReplies.name)
        snapshotsPrebound = true
        defer {
            snapshotsPrebound = false
            messages.removeScriptMessageHandler(forName: PreviewTrackSnapshotReplies.name, contentWorld: .page)
        }
        return try body()
    }
    private let pageToken = UUID().uuidString
    private var pageURL: URL?
    private var screenNumber: NSNumber?
    private var windowNumber = 0
    private var observingTrial = false
    private var navigation: WKNavigation?
    private var previewInput: PreviewScrollTrackGroup.Input?
    private var trialInput: PreviewScrollTrackGroup.Input?
    private var trialRole: PreviewScrollTrackGroup.Role?
    private var inventoryObservation = "notReached"
    private var hiddenViewportChange: String?
    private var hoverObservation = "notReached"
    private var clickObservation = "notReached"
    private var sampleDetails = ""
    private var lastHit = "none"
    private(set) var presses = 0
    private(set) var releases = 0
    private(set) var interaction: Evidence?
    struct ButtonObservation {
        let outcome: DirectTrackClick.Outcome
        let evidence: Evidence
        let input: DirectTrackClick.ButtonInput
        let elapsed: Duration
    }

    private var buttonObservation: ButtonObservation?

    func observeButtonClick(from start: Double, past target: Double, reposition: Bool) throws -> ButtonObservation {
        buttonObservation = nil
        _ = try verifyPage(from: start, past: target, reposition: reposition, trial: nil, observeButton: true)
        guard let buttonObservation else { throw fail(.click, .trackUnproven) }
        return buttonObservation
    }

    init(host: InteractionTestWindow, web: WKWebView) {
        self.host = host
        self.web = web
    }

    func verify(from start: Double, past target: Double, reposition: Bool) throws {
        _ = try verifyPage(from: start, past: target, reposition: reposition, trial: nil)
    }

    func measure(_ trial: PreviewScrollTrackGroup.Trial, from start: Double, past target: Double,
                 reposition: Bool) throws -> PreviewScrollTrackGroup.Sample {
        guard let sample = try verifyPage(from: start, past: target, reposition: reposition, trial: trial) else {
            throw fail(.click, .trackUnproven)
        }
        return sample
    }

    private func verifyPage(from start: Double, past target: Double, reposition: Bool,
                            trial: PreviewScrollTrackGroup.Trial?, observeButton: Bool = false) throws -> PreviewScrollTrackGroup.Sample? {
        guard let screen = window.screen else { throw fail(.initial, .pageChanged) }
        screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        windowNumber = window.windowNumber
        pageURL = web.url
        observingTrial = trial != nil
        trialInput = trial?.input
        trialRole = trial?.role
        hiddenViewportChange = nil
        let coordinator = web.navigationDelegate as? MarkdownPreviewView.Coordinator
        navigation = coordinator?.documentLoader.currentNavigation
        if let trial {
            if let markdown = trial.input.markdown {
                guard host.store.text == markdown, coordinator?.viewportIsReady == true,
                      let document = coordinator?.documentLoader.documentPageURL, document == pageURL,
                      navigation != nil else { throw fail(.initial, .pageChanged) }
                previewInput = trial.input
            } else {
                guard pageURL?.absoluteString == "about:blank", coordinator == nil else { throw fail(.initial, .pageChanged) }
            }
            if trial.role == .witness, trial.input.markdown != nil {
                guard try evaluate(PreviewScrollTrackGroup.writeObserver, at: .initial, step: "witness") as? Bool == true else {
                    throw fail(.initial, .javascript)
                }
            }
            if trial.role == .hidden {
                if trial.observingFault && trial.input == .stopped {
                    guard snapshotsPrebound else { throw fail(.initial, .javascript) }
                    let reply = snapshotReplies.request("return JSON.stringify(\(Self.hideTrackScript));", diagnose: "hideTrack")
                    sampleDetails = "hideTrack={\(snapshotReplies.requestDetail)}"
                    let value = try requireEvaluation(reply.map { $0.map { $0 as Any? } }, at: .initial, step: "hideTrack")
                    guard web.window === window, window.windowNumber == windowNumber, web.url == pageURL, !web.isLoading else {
                        throw fail(.initial, .pageChanged)
                    }
                    guard let value = value as? String,
                          let widths = try? JSONDecoder().decode([[Double]].self, from: Data(value.utf8)),
                          widths.count == 2, widths.allSatisfy({ $0.count == 6 && $0.allSatisfy(\.isFinite) }) else {
                        sampleDetails += " javascript=invalid javascriptStep=hideTrack"
                        throw fail(.initial, .javascript)
                    }
                    hiddenViewportChange = PreviewScrollTrackGroup.viewportDifference(widths[1], widths[0])
                } else {
                    let widths = try evaluate(Self.hideTrackScript, at: .initial, step: "hideTrack") as? [[Double]]
                    if let widths, widths.count == 2 {
                        hiddenViewportChange = PreviewScrollTrackGroup.viewportDifference(widths[1], widths[0])
                    }
                }
            }
        }
        let inventory = try trial.map { try reviewInput($0) }
        if let trial, inventory?.reviewed != true, !trial.observingFault { throw fail(.initial, .trackUnproven) }
        guard try evaluate(observerScript, at: .initial, step: "installObserver") as? Bool == true else {
            throw fail(.initial, .javascript)
        }
        let messages = web.configuration.userContentController
        if !snapshotsPrebound {
            messages.add(snapshotReplies, contentWorld: .page, name: PreviewTrackSnapshotReplies.name)
        }
        defer {
            if !snapshotsPrebound {
                messages.removeScriptMessageHandler(forName: PreviewTrackSnapshotReplies.name, contentWorld: .page)
            }
        }
        let link = screen.displayLink(target: display, selector: #selector(DisplayTicks.tick(_:)))
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }

        // These product pages already require fresh rAFs to prove settled
        // geometry. Sample them on that same clock during initial positioning.
        let usesFrames = trial?.input.markdown != nil
        try positionInitially(from: start, past: target, reposition: reposition, usesFrames: usesFrames)

        let expected = max(0, start - 8)
        let awake = try wake(at: expected, usesFrames: trial?.input == .halfScreen)
        let hover = try waitForHover(initial: awake.geometry, expected: expected, input: trial?.input)

        if let trial, let inventory {
            return try verifyControlled(trial, inventory: inventory, hover: hover, past: target)
        }

        defer { if observeButton { web.evaluateJavaScript("window.__md2TrackProbe?.stopButton()", completionHandler: nil) } }
        let beforeClick: Sample
        if observeButton {
            let point = hover.target.point
            beforeClick = try read(.click, expression: "window.__md2TrackProbe?.armButton(\(point.x),\(point.y))",
                                   step: "phaseStart", button: true)
            guard beforeClick.visible, beforeClick.button?.matches(downs: 0) == true else {
                throw fail(.click, .hitChanged)
            }
        } else {
            beforeClick = try startPhase(.click)
        }
        guard beforeClick.geometry == hover.sample.geometry, let fresh = try candidate(for: beforeClick.geometry),
              fresh.point == hover.target.point, fresh.matchesRoute(hover.target),
              !fresh.hasNativeTrack || fresh.part == .incrementPage else { throw fail(.click, .hitChanged) }
        let down = try host.previewMouseEvent(.leftMouseDown, at: fresh.point, in: web)
        let up = try host.previewMouseEvent(.leftMouseUp, at: fresh.point, in: web)
        presses += 1
        web.mouseDown(with: down)
        releases += 1
        web.mouseUp(with: up)
        let released = ContinuousClock.now
        if observeButton {
            buttonObservation = try observeDirectButton(hover, before: beforeClick, route: fresh, target: target, released: released)
            return nil
        }
        var decision = DirectTrackClick(baseline: beforeClick.clickSample, target: target)
        var cause: Cause?
        _ = try wait(.click) { sample in
            guard sample.geometry.hasSameViewport(as: beforeClick.geometry),
                  let current = try self.candidate(for: beforeClick.geometry), current.matchesRoute(fresh)
            else { throw self.fail(.click, .hitChanged) }
            self.interaction = self.evidence(hover, before: beforeClick, after: sample)
            cause = decision.observeTrack(y: sample.geometry.y, scrolls: sample.scrolls, downs: sample.downs)
            return cause != nil
        }
        throw fail(.click, cause ?? .trackUnproven)
    }

    private func observeDirectButton(_ hover: HoverEvidence, before: Sample, route: Hover, target: Double,
                                     released: ContinuousClock.Instant) throws -> ButtonObservation {
        let deadline = released + DirectTrackClick.limit
        var decision = DirectTrackClick(baseline: before.clickSample, target: target)
        var tick = display.count
        while ContinuousClock.now < deadline {
            guard display.count > tick else {
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                continue
            }
            tick = display.count
            do {
                let sample = try read(.click, expression: "window.__md2TrackProbe?.snapshot()", before: deadline, button: true)
                guard sample.visible, sample.button?.hit != false, sample.geometry.hasSameViewport(as: before.geometry),
                      let current = try candidate(for: before.geometry), current.point == route.point, current.matchesRoute(route)
                else { throw fail(.click, .hitChanged) }
                guard let received = snapshotReplies.receivedAt else { throw fail(.click, .javascript) }
                let elapsed = released.duration(to: received)
                let evidence = evidence(hover, before: before, after: sample)
                interaction = evidence
                decision.observeButton(sample.clickSample, at: elapsed)
                let input = sample.button
                clickObservation = "stage=click tick=\(sample.display) elapsed=\(elapsed) y=\(before.geometry.y)/"
                    + "\(input?.releaseY.map { String($0) } ?? "missing")/\(sample.geometry.y) "
                    + "scrolls=\(before.scrolls)/\(sample.scrolls) downs=\(before.downs)/\(sample.downs) "
                    + "BUTTON events=\(input?.counts ?? []) valid=\(input?.valid == true) route=true "
                    + "lastValidRequest={\(snapshotReplies.requestDetail)}"
                let outcome = decision.finish(at: elapsed, deadline: false)
                switch outcome {
                case .pending: continue
                case .rejected(let stage, let cause): throw fail(stage, cause)
                case .observedStationary, .advanced:
                    guard let input else { throw fail(.click, .trackUnproven) }
                    print("MD2_TRACK_BUTTON \(outcome) \(clickObservation)")
                    return ButtonObservation(outcome: outcome, evidence: evidence, input: input, elapsed: elapsed)
                }
            } catch let failure as Failure {
                decision.reject(failure)
                throw decision.failure ?? failure
            }
        }
        if case .rejected(let stage, let cause) = decision.finish(at: released.duration(to: .now), deadline: true) {
            throw fail(stage, cause)
        }
        throw fail(.click, .trackUnproven)
    }

    static func matchesHoverPosition(_ position: Double, expected: Double) -> Bool {
        abs(position - expected) <= 1
    }

    static func witnessFailure(before: [String: Int]?, after: [String: Int]?) -> Cause? {
        guard let before, let after else { return .trackUnproven }
        return after == before ? nil : .bodyPointerDown
    }

    private func waitForHover(initial: Geometry, expected: Double,
                              input: PreviewScrollTrackGroup.Input?) throws -> HoverEvidence {
        guard var hovered = try candidate(for: initial) else { throw fail(.hover, .hitChanged) }
        var beforeHover = try startPhase(.hover)
        var stability = DisplayStability()
        var clock: Clock?
        var geometry = initial
        var starts = 1
        var comparisons = 0
        var latestWebFrame = beforeHover.frames
        var lastWebAdvanceAtDisplay = beforeHover.display
        guard !observingTrial || (hovered.hit === web || hovered.hasNativeTrack) else { throw fail(.hover, .hitChanged) }
        (observingTrial ? hovered.hit : web).mouseMoved(with: try host.previewMouseEvent(.mouseMoved, at: hovered.point, in: web))
        let ready = try wait(.hover, firstSnapshotAfterGeometryChange: input == .geometryChange) { sample in
            guard let current = try self.candidate(for: sample.geometry), current.matchesRoute(hovered) else {
                self.hoverObservation = "routeMatches=false starts=\(starts)"
                throw self.fail(.hover, .hitChanged)
            }
            if current.point != hovered.point || sample.geometry != geometry {
                hovered = current
                geometry = sample.geometry
                beforeHover = try self.startPhase(.hover)
                starts += 1
                stability = DisplayStability()
                latestWebFrame = beforeHover.frames
                lastWebAdvanceAtDisplay = beforeHover.display
                self.hoverObservation = "routeMatches=true geometryRestart=true starts=\(starts)"
                (self.observingTrial ? current.hit : self.web).mouseMoved(with: try self.host.previewMouseEvent(.mouseMoved, at: current.point, in: self.web))
                return false
            }
            stability.observe(sample)
            let webAdvanced = sample.frames > latestWebFrame
            if webAdvanced { lastWebAdvanceAtDisplay = sample.display }
            latestWebFrame = sample.frames
            let atExpectedPosition = Self.matchesHoverPosition(sample.geometry.y, expected: expected)
            self.hoverObservation = "routeMatches=true starts=\(starts) atExpectedPosition=\(atExpectedPosition) "
                + "nativeTrack=\(current.hasNativeTrack) nativeIncrementPage=\(current.part == .incrementPage) "
                + "webAdvanced=\(webAdvanced) webFrames=\(sample.frames - beforeHover.frames) webStable=\(sample.stable) "
                + "frameGeometryMatches=\(sample.frameGeometry == sample.geometry.dom) "
                + "displaySinceWebAdvance=\(sample.display - lastWebAdvanceAtDisplay) displayStable=\(stability.comparisons)"
            guard atExpectedPosition else { return false }
            if current.hasNativeTrack {
                if current.part == .incrementPage { clock = .nativeScroller }
            } else if input != .stopped && input != .geometryChange,
                      webAdvanced, sample.frames - beforeHover.frames >= 16, sample.stable >= 3,
                      sample.frameGeometry == sample.geometry.dom {
                clock = .web
                comparisons = sample.stable
            } else if (input == nil || input == .stopped || (input == .geometryChange && starts > 1)),
                      sample.display - lastWebAdvanceAtDisplay >= 16, stability.comparisons >= 3 {
                clock = .display
                comparisons = stability.comparisons
            }
            return clock != nil
        }
        guard let clock else { throw fail(.hover, .timeout) }
        return HoverEvidence(target: hovered, clock: clock, sample: ready, phase: beforeHover,
                             stableComparisons: comparisons, starts: starts)
    }

    private func candidate(for geometry: Geometry) throws -> Hover? {
        let content = geometry.height, viewport = geometry.viewport
        let available = content - viewport
        guard available > 0, geometry.bounds.width > 10, geometry.bounds.height > 0 else { return nil }
        let knobFraction = viewport / content
        let knobEnd = (geometry.y / available) * (1 - knobFraction) + knobFraction
        let fraction = max(0.7, min(0.88, knobEnd + (1 - knobEnd) / 2))
        guard fraction > knobEnd else { return nil }
        let point = NSPoint(x: geometry.bounds.width - 5, y: geometry.bounds.height * fraction)
        let move = try host.previewMouseEvent(.mouseMoved, at: point, in: web)
        guard let root = window.contentView,
              let hit = root.hitTest(root.convert(move.locationInWindow, from: nil)) else { return nil }
        lastHit = hit === web ? "web" : hit.isDescendant(of: web) ? "webDescendant" : "outside"
        guard hit === web || hit.isDescendant(of: web) else { return nil }
        var scrollers = host.descendants(NSScroller.self, in: web)
        if let enclosing = web.enclosingScrollView?.verticalScroller, !scrollers.contains(where: { $0 === enclosing }) {
            scrollers.append(enclosing)
        }
        let tracks = scrollers.filter {
            !$0.isHiddenOrHasHiddenAncestor && $0.bounds.height > $0.bounds.width && $0.alphaValue > 0
        }
        let track = tracks.first { $0 === hit || hit.isDescendant(of: $0) }
        let scrollable: NSView = (track?.enclosingScrollView ?? hit.enclosingScrollView) as NSView? ?? web
        return Hover(point: point, hit: hit, scrollable: scrollable,
                     part: track?.testPart(move.locationInWindow), track: track,
                     verticalTracks: tracks.map(ObjectIdentifier.init))
    }

    private struct Inventory: Equatable {
        let dom: String
        let native: String
        let reviewed: Bool
    }

    private func reviewInput(_ trial: PreviewScrollTrackGroup.Trial, stage: Stage = .initial) throws -> Inventory {
        let checksWorlds = trial.input.markdown != nil
        let worldChecks = checksWorlds ? """
            , typeof window.__md2CaptureAnchor === 'function',
              typeof window.__md2RemoteImagesAllowed === 'undefined'
            """ : ""
        let script = """
            [JSON.stringify([Array.from(document.scripts, e => [e.type, e.getAttribute('src'), e.textContent]),
              Array.from(document.querySelectorAll('*')).flatMap(e => Array.from(e.attributes)
                .filter(a => a.name.startsWith('on')).map(a => [a.name, a.value])),
              document.querySelectorAll('iframe,object,embed').length])\(worldChecks)]
            """
        guard let output = try evaluate(script, at: stage, step: "domInventory") as? [Any],
              output.count == (checksWorlds ? 3 : 1), let rendered = output.first as? String else {
            throw fail(stage, .javascript)
        }
        let observer = PreviewScrollTrackGroup.writeObserver
        let configured = web.configuration.userContentController.userScripts
        let witnesses = configured.filter { $0.source == observer }
        let expectsDocumentStart = trial.role == .witness && trial.input.markdown == nil
        let witnessIsValid = witnesses.count == (expectsDocumentStart ? 1 : 0)
            && witnesses.allSatisfy { $0.injectionTime == .atDocumentStart && $0.isForMainFrameOnly }
        let registered = PreviewScrollTrackGroup.nativeRegistration(configured.filter { $0.source != observer })
        let dom = PreviewScrollTrackGroup.digest(Data(rendered.utf8))
        let nativeBytes = PreviewScrollTrackGroup.nativeInventoryBytes(registered)
        let native = PreviewScrollTrackGroup.digest(nativeBytes)
        let expected = trial.input.reviewedInventory
        var pageWorldMatches: Bool?
        var clientWorldMatches: Bool?
        if checksWorlds {
            let clientWorld = try evaluate("""
                typeof window.__md2CaptureAnchor === 'undefined' && window.__md2RemoteImagesAllowed === false
                """, at: stage, world: .defaultClient, step: "clientWorld") as? Bool
            pageWorldMatches = output[1] as? Bool == true && output[2] as? Bool == true
            clientWorldMatches = clientWorld == true
        } else if expectsDocumentStart {
            pageWorldMatches = try evaluate("typeof window.__md2TrackWrites === 'function'", at: stage,
                                            step: "witnessWorld") as? Bool == true
        }
        let domMatches = dom == expected.dom
        let nativeMatches = native == expected.native
        let fixtureMatches = trial.loadedFixtureSource == trial.input.fixtureSource
        let nonpersistent = !web.configuration.websiteDataStore.isPersistent
        let unitZoom = web.pageZoom == 1
        let reviewed = domMatches && nativeMatches && witnessIsValid && pageWorldMatches != false && clientWorldMatches != false
            && fixtureMatches && nonpersistent && unitZoom
        let domParts = (try? JSONSerialization.jsonObject(with: Data(rendered.utf8))) as? [Any]
        let scriptCount = (domParts?.first as? [Any])?.count ?? 0
        let handlerCount = domParts.flatMap { $0.count > 1 ? ($0[1] as? [Any])?.count : nil } ?? 0
        let embeddedCount = domParts.flatMap { $0.count > 2 ? $0[2] as? Int : nil } ?? 0
        inventoryObservation = "stage=\(stage == .initial ? "initial" : "click") domMatches=\(domMatches) nativeMatches=\(nativeMatches) "
            + "witnessMatches=\(witnessIsValid) registeredCount=\(registered.count) witnessCount=\(witnesses.count) "
            + "scriptCount=\(scriptCount) handlerCount=\(handlerCount) embeddedCount=\(embeddedCount) "
            + "mainFrameOnlyCount=\(configured.filter(\.isForMainFrameOnly).count) "
            + "documentStartCount=\(configured.filter { $0.injectionTime == .atDocumentStart }.count) "
            + "pageWorldMatches=\(pageWorldMatches.map(String.init) ?? "notRequired") "
            + "clientWorldMatches=\(clientWorldMatches.map(String.init) ?? "notRequired") "
            + "fixtureMatches=\(fixtureMatches) nonpersistent=\(nonpersistent) unitZoom=\(unitZoom)"
        if !nativeMatches, trial.input.markdown != nil {
            let slots = PreviewScrollTrackGroup.reviewedNativeSlotMatches(registered)
            let endings = registered.prefix(10).map { row in
                let tail = row[3].utf8.suffix(2)
                if tail.elementsEqual([13, 10]) { return 3 }
                if tail.last == 10 { return 1 }
                return tail.last == 13 ? 2 : 0
            }
            inventoryObservation += " metadataMatchIndices=\(slots.metadata) sourceMatchIndices=\(slots.source)"
                + " sourceEndings=\(endings) foundationWireMatchesCanonical=\((try? JSONEncoder().encode(registered)) == nativeBytes)"
            let overlayWidth = PreviewScrollTrackGroup.nativeOverlayWidth
            let clause = PreviewScrollTrackGroup.overlayWidthClause(overlayWidth)
            let firstHasOverlayWidth = registered.first.map { $0[3].components(separatedBy: clause).count == 2 } ?? false
            inventoryObservation += " nativeOverlayWidth=\(overlayWidth) firstScriptHasOverlayWidth=\(firstHasOverlayWidth)"
        }
        return Inventory(dom: dom, native: native, reviewed: reviewed)
    }

    private func verifyControlled(_ trial: PreviewScrollTrackGroup.Trial, inventory: Inventory,
                                  hover: HoverEvidence, past target: Double) throws -> PreviewScrollTrackGroup.Sample {
        let role = trial.role
        let track = role == .hidden ? "reservedHidden" : "visible"
        let usesFrames = trial.input == .halfScreen && hover.clock == .web
        let frameBounds = usesFrames ? web.bounds : nil
        let frameToken = usesFrames ? snapshotReplies.beginFrames() : nil
        defer {
            if let frameToken {
                snapshotReplies.endFrames()
                web.evaluateJavaScript("window.__md2TrackProbe?.stopFrames('\(frameToken)')")
            }
        }
        clickObservation = "phase=arm clock=\(hover.clock.rawValue)"
        let arm = "window.__md2TrackProbe.arm('\(role.rawValue)')"
        let before = try read(.click, expression: frameToken.map {
            "(\(arm), window.__md2TrackProbe.start('\($0)'))"
        } ?? arm)
        guard before.geometry == hover.sample.geometry, let baseline = before.proof,
              let layout = baseline["layout"] as? String,
              baseline["track"] as? String == track else {
            throw fail(.click, .trackUnproven)
        }
        guard let fresh = try candidate(for: before.geometry), fresh.matchesRoute(hover.target),
              fresh.point == hover.target.point else { throw fail(.click, .hitChanged) }
        // There is no public processing receipt for a visible native track in
        // this harness. A synchronous mouseDown there can enter a tracking loop.
        guard !fresh.hasNativeTrack, fresh.hit === web else { throw fail(.click, .trackUnproven) }
        let flags: NSEvent.ModifierFlags = role == .option ? .option : []
        let down = try host.previewMouseEvent(.leftMouseDown, at: fresh.point, in: web, modifiers: flags)
        let up = try host.previewMouseEvent(.leftMouseUp, at: fresh.point, in: web, modifiers: flags)
        guard down.window === window, up.window === window, down.locationInWindow == up.locationInWindow,
              let root = window.contentView,
              root.hitTest(root.convert(down.locationInWindow, from: nil)) === fresh.hit else {
            throw fail(.click, .hitChanged)
        }
        let pressTick = display.count
        let expectedCoordinates = [fresh.point.x, fresh.point.y, fresh.point.x, fresh.point.y]
        func matchesCoordinates(_ proof: [String: Any]) -> Bool {
            guard let positions = proof["coordinates"] as? [Double], positions.count == 4 else { return false }
            return zip(positions, expectedCoordinates).allSatisfy { abs($0.0 - $0.1) <= 1 }
        }
        presses += 1
        fresh.hit.mouseDown(with: down)
        releases += 1
        fresh.hit.mouseUp(with: up)
        clickObservation = "phase=dispatched clock=\(hover.clock.rawValue) routeMatches=true"

        func verifiesRelease(_ sample: Sample, proof: [String: Any], events: [Int]) -> Bool {
            presses == 1 && releases == 1 && sample.downs == before.downs + 1
                && events.prefix(4).elementsEqual([1, 1, 1, 1])
                && proof["layout"] as? String == layout && matchesCoordinates(proof)
        }
        var rolledBackRelease = false
        var lastTick = pressTick
        var samples = 0
        var stable = DisplayStability()
        let after = try wait(.click, frameBounds: frameBounds, afterWebFrame: usesFrames ? before.frames : nil) { sample in
            self.clickObservation = "phase=sample clock=\(hover.clock.rawValue) routeMatches=false"
            guard sample.geometry.hasSameViewport(as: before.geometry), let current = try self.candidate(for: before.geometry),
                  current.matchesRoute(fresh) else { throw self.fail(.click, .hitChanged) }
            self.clickObservation = "phase=proof clock=\(hover.clock.rawValue) routeMatches=true"
            self.interaction = self.evidence(hover, before: before, after: sample)
            guard let proof = sample.proof, let events = proof["events"] as? [Int], events.count == 7,
                  let integrity = proof["invalid"] as? Int, integrity == 0,
                  proof["track"] as? String == track else {
                throw self.fail(.click, .trackUnproven)
            }
            if usesFrames {
                guard events.prefix(5).allSatisfy({ (0...1).contains($0) }), (0...1).contains(events[6]) else {
                    throw self.fail(.click, .trackUnproven)
                }
                // A report queued before the tracked release cannot supply a
                // completion sample, even if it reaches the host afterward.
                guard events.prefix(4).elementsEqual([1, 1, 1, 1]) else { return false }
            }
            if role == .witness {
                if let cause = Self.witnessFailure(before: baseline["writes"] as? [String: Int],
                                                   after: proof["writes"] as? [String: Int]) {
                    self.clickObservation += " witness=\(cause.rawValue)"
                    let proofPoint = trial.observingFault ? ScrollAuditRejection.witness(
                        before: baseline["writes"] as? [String: Int], after: proof["writes"] as? [String: Int],
                        completeInput: verifiesRelease(sample, proof: proof, events: events) && (0...1).contains(events[4])) : nil
                    throw self.fail(.click, cause, audit: proofPoint)
                }
            }
            if sample.display > lastTick { samples += 1; lastTick = sample.display }
            if role == .hidden {
                self.clickObservation += " phase=hidden samples=\(samples) geometryMatches=\(sample.geometry == before.geometry) "
                    + "scrollDelta=\(sample.scrolls - before.scrolls) scroll=\(events[5]) scrollEnd=\(events[6])"
                guard sample.geometry == before.geometry, sample.scrolls == before.scrolls, events[5] == 0, events[6] == 0 else {
                    let proofPoint = trial.observingFault ? ScrollAuditRejection.hidden(violated: true,
                        completeInput: verifiesRelease(sample, proof: proof, events: events) && events[4] == 1) : nil
                    throw self.fail(.click, sample.downs > before.downs ? .bodyPointerDown : .trackUnproven, audit: proofPoint)
                }
                return samples >= 32
            }
            stable.observe(sample)
            let readiness = ClickReadiness(samples: samples, stableComparisons: stable.comparisons,
                beyondTarget: sample.geometry.y > target, scrollDelta: sample.scrolls - before.scrolls,
                sameLastPosition: sample.lastScrollY == sample.geometry.y,
                scrollEvents: events[5], scrollEnds: events[6])
            self.clickObservation += " \(readiness.observation)"
            let releaseY = proof["releaseY"] as? Double
            if role == .ordinary, readiness.rejectsRolledBackRelease(
                reviewed: inventory.reviewed,
                crossedOnRelease: releaseY.map { $0.isFinite && $0 > target } == true
            ), events.prefix(5).elementsEqual([1, 1, 1, 1, 0]), sample.downs == before.downs + 1,
               proof["layout"] as? String == layout, matchesCoordinates(proof) {
                rolledBackRelease = true
                self.clickObservation += " unreviewedReleaseCrossedTarget=true"
                // Take this verified release to the normal final audit. Its
                // unreviewed input still prevents it from passing that audit.
                return true
            }
            return readiness.firstMissing == nil
        }
        guard let proof = after.proof, let events = proof["events"] as? [Int],
              presses == 1, releases == 1, after.downs == before.downs + 1,
              Array(events.prefix(4)) == [1, 1, 1, 1], events[4] == (role == .hidden ? 1 : 0),
              proof["layout"] as? String == layout,
              matchesCoordinates(proof) else { throw fail(.click, .trackUnproven) }
        let reviewedAfter = try reviewInput(trial, stage: .click)
        let final = try read(.click, expression: "window.__md2TrackProbe.snapshot()")
        let finalMatches = reviewedAfter == inventory && final.geometry == after.geometry
            && final.scrolls == after.scrolls && final.downs == after.downs
            && final.proof?["events"] as? [Int] == events
            && final.proof?["layout"] as? String == layout
            && final.proof?["track"] as? String == track
            && final.proof?["writes"] as? [String: Int] == proof["writes"] as? [String: Int]
        guard inventory.reviewed, finalMatches else {
            let proofPoint = trial.observingFault ? ScrollAuditRejection.final(reviewed: inventory.reviewed,
                verified: finalMatches && (final.proof?["invalid"] as? Int == 0)
                    && (final.proof.map(matchesCoordinates) == true), rolledBackRelease: rolledBackRelease) : nil
            throw fail(.click, .trackUnproven, audit: proofPoint)
        }
        guard let screenNumber, let token = UUID(uuidString: pageToken), let interaction else {
            throw fail(.click, .pageChanged)
        }
        return .init(token: token, window: trial.windows.identity(of: window), windowNumber: windowNumber,
                     viewport: before.geometry.dom, hiddenViewportChange: hiddenViewportChange, point: fresh.point,
                     windowPoint: down.locationInWindow, windowSize: window.frame.size, screen: screenNumber,
                     layout: layout, receiver: String(describing: type(of: fresh.hit)), y: after.geometry.y,
                     evidence: interaction)
    }

    private func evidence(_ hover: HoverEvidence, before: Sample, after: Sample) -> Evidence {
        Evidence(clock: hover.clock, scrollsBefore: before.scrolls, scrollsAfter: after.scrolls,
                 downsBefore: before.downs, downsAfter: after.downs, position: after.geometry.y,
                 height: after.geometry.height, webFrames: after.frames,
                 hoverWebFrames: hover.sample.frames - hover.phase.frames,
                 hoverDisplayTicks: hover.sample.display - hover.phase.display,
                 stableComparisons: hover.stableComparisons, hoverStarts: hover.starts)
    }

    private func startPhase(_ stage: Stage) throws -> Sample {
        try read(stage, expression: "window.__md2TrackProbe?.start()", step: "phaseStart")
    }

    private func wake(at expected: Double, usesFrames: Bool) throws -> Sample {
        var stability = DisplayStability()
        func provesWake(_ sample: Sample, before: Sample) -> Bool {
            stability.observe(sample)
            return WakeFrameDeadline.provesWake(y: sample.geometry.y, expected: expected, scrolls: sample.scrolls,
                before: before.scrolls, lastScrollY: sample.lastScrollY,
                webStable: sample.frameGeometry == sample.geometry.dom && sample.stable >= 3,
                displayComparisons: stability.comparisons)
        }

        guard usesFrames else {
            let before = try startPhase(.wake)
            _ = try evaluate("scrollBy(0,-8); true", at: .wake)
            return try wait(.wake) { provesWake($0, before: before) }
        }
        let bounds = web.bounds
        let start = ContinuousClock.now
        let deadline = start + .seconds(3)
        let token = snapshotReplies.beginWakeFrames(start: start, end: deadline) { [display] in display.count }
        defer {
            snapshotReplies.endFrames()
            web.evaluateJavaScript("window.__md2TrackProbe?.stopFrames('\(token)')", completionHandler: nil)
        }
        let before = try read(.wake, expression: """
            (() => {
                const before = window.__md2TrackProbe.start('\(token)');
                scrollBy(0,-8);
                return before;
            })()
            """, step: "wakeStart", before: deadline)
        guard before.geometry.bounds == bounds else { throw fail(.wake, .hitChanged) }
        return try wait(.wake, frameBounds: bounds, afterWebFrame: before.frames, wakeDeadline: deadline) {
            provesWake($0, before: before)
        }
    }

    private func positionInitially(from start: Double, past target: Double, reposition: Bool,
                                   usesFrames: Bool) throws {
        let bounds = usesFrames ? web.bounds : nil
        let token = usesFrames ? snapshotReplies.beginFrames() : nil
        defer {
            if token != nil {
                snapshotReplies.endFrames()
                web.evaluateJavaScript("window.__md2TrackProbe?.stopFrames()")
            }
        }
        let initial: Sample
        if let token {
            initial = try read(.initial, expression: "window.__md2TrackProbe?.start('\(token)')", step: "phaseStart")
        } else {
            initial = try startPhase(.initial)
        }
        var needsPositioning = reposition
        _ = try wait(.initial, frameBounds: bounds) { sample in
            guard !self.observingTrial || sample.visible else { return false }
            // Wait for the mode-entry pin and Find to finish changing layout.
            if usesFrames && (sample.frames - initial.frames < 12 || sample.stable < 10) { return false }
            if needsPositioning {
                _ = try self.evaluate("scrollTo(0, \(start)); true", at: .initial, step: "position")
                needsPositioning = false
                return false
            }
            return abs(sample.geometry.y - start) <= 1 && sample.geometry.height - sample.geometry.viewport > target
        }
    }

    private func wait(_ stage: Stage, frameBounds: CGRect? = nil, afterWebFrame: Int? = nil,
                      firstSnapshotAfterGeometryChange: Bool = false, wakeDeadline: ContinuousClock.Instant? = nil,
                      until isReady: (Sample) throws -> Bool) throws -> Sample {
        var last: Sample?
        var error: Error?
        var sampledTick = display.count
        var frameDeadline = ContinuousClock.now + .milliseconds(600)
        var lastWebFrame = afterWebFrame
        var awaitGeometryChange = firstSnapshotAfterGeometryChange
        host.spin(until: {
            if let wakeDeadline {
                let now = ContinuousClock.now
                if let problem = snapshotReplies.wakeFrameProblem(at: now) {
                    sampleDetails = "\(snapshotReplies.wakeDetail) failure=\(problem) lastValid={\(sampleDetails)}"
                    error = fail(stage, .javascript)
                    return true
                }
                if now >= wakeDeadline {
                    sampleDetails = "\(snapshotReplies.wakeDetail) lastValid={\(sampleDetails)}"
                    error = fail(stage, .timeout)
                    return true
                }
            } else if frameBounds != nil, ContinuousClock.now >= frameDeadline {
                do { _ = try requireEvaluation(nil, at: stage, step: "snapshot") }
                catch let failure { error = failure }
                return true
            }
            // Multiple WebKit round trips on one display tick cannot add
            // independent observations and compete with input processing.
            guard self.display.count > sampledTick else { return false }
            sampledTick = self.display.count
            do {
                let sample: Sample
                if let frameBounds {
                    if observingTrial { host.deliverTrackWindowEvents() }
                    if wakeDeadline != nil, let problem = snapshotReplies.wakeFrameProblem(at: .now) {
                        sampleDetails = "\(snapshotReplies.wakeDetail) failure=\(problem) lastValid={\(sampleDetails)}"
                        throw fail(stage, .javascript)
                    }
                    if let wakeDeadline, ContinuousClock.now >= wakeDeadline { throw fail(stage, .timeout) }
                    guard let frame = snapshotReplies.takeFrame() else { return false }
                    let response = try requireEvaluation(frame.map { $0 as Any? }, at: stage, step: "snapshot")
                    sample = try decodeSample(response, at: stage, tick: sampledTick, bounds: frameBounds)
                    if let previousFrame = lastWebFrame {
                        guard sample.frames > previousFrame else { return false }
                        lastWebFrame = sample.frames
                    }
                    frameDeadline = ContinuousClock.now + .milliseconds(600)
                } else {
                    let afterGeometryChange = awaitGeometryChange
                    awaitGeometryChange = false
                    sample = try read(stage, expression: "window.__md2TrackProbe?.snapshot()",
                                      afterGeometryChange: afterGeometryChange)
                }
                if try isReady(sample) { last = sample }
            } catch let failure { error = failure }
            return last != nil || error != nil
        }, timeout: 3)
        if let error { throw error }
        guard let last else { throw fail(stage, .timeout) }
        return last
    }

    private func read(_ stage: Stage, expression: String, step: String = "snapshot",
                      afterGeometryChange: Bool = false, before deadline: ContinuousClock.Instant? = nil,
                      button: Bool = false) throws -> Sample {
        // Request and record one sample at a time. Count its request tick, so
        // frames passing while IPC is in flight cannot add stable comparisons.
        if observingTrial { host.deliverTrackWindowEvents() }
        let tick = display.count
        let bounds = web.bounds
        let response: Any?
        let envelopeScript = """
            const value = \(expression);
            return JSON.stringify({value, type:typeof window.__md2TrackProbe});
            """
        if step == "snapshot" || step == "wakeStart" {
            let result = snapshotReplies.request(envelopeScript, afterGeometryChange: afterGeometryChange, before: deadline,
                                                 diagnose: step == "wakeStart" ? step : nil)
                .map { $0.map { $0 as Any? } }
            if button, TrackSnapshotReplyPolicy.failureCause(result) != nil {
                sampleDetails += " failedRequest={\(snapshotReplies.requestDetail)}"
            }
            if step == "wakeStart", TrackSnapshotReplyPolicy.failureCause(result) != nil {
                sampleDetails = "failedRequest={\(snapshotReplies.requestDetail)} lastValid={\(sampleDetails)}"
            }
            response = try requireEvaluation(result, at: stage, step: step)
        } else {
            response = try evaluate("(() => {\(envelopeScript)})()", at: stage, step: step)
        }
        return try decodeSample(response, at: stage, tick: tick, bounds: bounds, button: button)
    }

    private func decodeSample(_ response: Any?, at stage: Stage, tick: Int, bounds: CGRect,
                              button: Bool = false) throws -> Sample {
        let raw = response as? String
        let envelope = raw.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String: Any]
        if button, envelope == nil {
            sampleDetails += " failedRequest={\(snapshotReplies.requestDetail) invalidEnvelope=true}"
            throw fail(stage, .javascript)
        }
        let page = envelope?["value"] as? [String: Any]
        let visible = page?["visibility"] as? String == "visible" && window.occlusionState.contains(.visible)
        let coordinator = web.navigationDelegate as? MarkdownPreviewView.Coordinator
        let proof = page?["proof"] as? [String: Any]
        let events = proof?["events"] as? [Int]
        let eventCounts = events.flatMap { $0.count == 7 ? $0.map(String.init).joined(separator: ",") : nil }
        let scrollEndAPI = (page?["scrollEndAPI"] as? [Bool]).flatMap {
            $0.count == 3 ? $0.map { $0 ? "1" : "0" }.joined(separator: ",") : nil
        }
        let scrollEndTargets = (proof?["scrollEndTargets"] as? [Int]).flatMap {
            $0.count == 4 ? $0.map(String.init).joined(separator: ",") : nil
        }
        let endTrace = page?["scrollEndTrace"] as? [String: Any]
        func traceCounts(_ key: String, count: Int) -> String {
            guard let values = endTrace?[key] as? [Int], values.count == count else { return "notAvailable" }
            return values.map(String.init).joined(separator: ",")
        }
        let target = (page?["lastDown"] as? [Any]).flatMap { $0.count > 2 ? $0[2] as? String : nil }
        let targetTag = target.map { ["BUTTON", "MAIN", "BODY", "HTML"].contains($0) ? $0 : "other" } ?? "none"
        sampleDetails = "displayTick=\(tick) displayAdvance=\(display.count - tick) visible=\(visible) "
            + "ready=\(page?["ready"] as? String == "complete") lastDownTag=\(targetTag) "
            + "downs=\(page?["downs"] as? Int ?? 0) webFrames=\(page?["frames"] as? Int ?? 0) "
            + "eventCounts=\(eventCounts ?? "notAvailable") "
            + "scrollEndAPIDocWindowElement=\(scrollEndAPI ?? "notAvailable") "
            + "scrollEndTargetDocWindowOtherUntrusted=\(scrollEndTargets ?? "notAvailable") "
            + "endLayersDocRootWindow=\(traceCounts("layers", count: 3)) "
            + "endDistinctSharedRepeatedUntrustedWrongPage=\(traceCounts("identity", count: 5)) "
            + "endPhaseBeforeArmPressScrollAfterScroll=\(traceCounts("phases", count: 4)) "
            + "endTargetsDocRootWindowOther=\(traceCounts("targets", count: 4)) "
            + "endTraceArmed=\((endTrace?["armed"] as? Bool).map(String.init) ?? "notAvailable") "
            + "endTraceSamePage=\((endTrace?["samePage"] as? Bool).map(String.init) ?? "notAvailable") "
            + "endTraceHasRoot=\((endTrace?["hasRoot"] as? Bool).map(String.init) ?? "notAvailable") "
            + "invalidEvents=\((proof?["invalid"] as? Int).map(String.init) ?? "notAvailable")"
        guard window.isVisible, window.windowNumber == windowNumber, web.window === window, !web.isLoading,
              window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber == screenNumber,
              web.url == pageURL, coordinator?.isLoaded != false,
              let page, page["token"] as? String == pageToken, page["ready"] as? String == "complete",
              !observingTrial || stage == .initial || visible,
              navigation == nil || coordinator?.documentLoader.currentNavigation === navigation,
              let geometry = page["geometry"] as? [Double], geometry.count == 6,
              let scrolls = page["scrolls"] as? Int, let downs = page["downs"] as? Int,
              let frames = page["frames"] as? Int, let stable = page["stable"] as? Int else {
            throw fail(stage, .pageChanged)
        }
        if let input = previewInput {
            guard coordinator?.viewportIsReady == true, coordinator?.hasContentInFlight == false,
                  (coordinator?.lastFindQuery ?? "") == (input.findQuery ?? ""),
                  host.store.text == input.markdown else { throw fail(stage, .pageChanged) }
        }
        guard bounds == web.bounds else { throw fail(stage, .hitChanged) }
        var sample = Sample(geometry: Geometry(dom: geometry, bounds: bounds), scrolls: scrolls,
                            lastScrollY: page["lastScrollY"] as? Double,
                            downs: downs, frames: frames, stable: stable,
                            frameGeometry: page["frameGeometry"] as? [Double] ?? [], display: tick, visible: visible,
                            proof: page["proof"] as? [String: Any])
        if button {
            guard geometry.allSatisfy(\.isFinite), geometry[2] == bounds.height, geometry[3] == bounds.width,
                  geometry[4] == bounds.width, geometry[5] == bounds.height else {
                throw fail(stage, .hitChanged)
            }
            if let input = page["button"] as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: input) {
                sample.button = try? JSONDecoder().decode(DirectTrackClick.ButtonInput.self, from: data)
            }
        }
        return sample
    }

    private func evaluate(_ expression: String, at stage: Stage, world: WKContentWorld = .page,
                          step: String = "other") throws -> Any? {
        var result: Result<Any?, Error>?
        if world == .page {
            web.evaluateJavaScript(expression) { value, error in
                result = error.map(Result.failure) ?? .success(value)
            }
        } else {
            web.evaluateJavaScript(expression, in: nil, in: world) { answer in
                result = answer.map { $0 as Any? }
            }
        }
        host.spin(until: { result != nil }, timeout: 0.6)
        return try requireEvaluation(result, at: stage, step: step)
    }

    private func requireEvaluation(_ result: Result<Any?, Error>?, at stage: Stage, step: String) throws -> Any? {
        let cause = TrackSnapshotReplyPolicy.failureCause(result)
        switch result {
        case .success(let value): return value
        case .failure:
            sampleDetails += " javascript=failed javascriptStep=\(step)"
            throw fail(stage, cause ?? .javascript)
        case nil:
            sampleDetails += " javascript=timeout javascriptStep=\(step)"
            if stage == .initial {
                let coordinator = web.navigationDelegate as? MarkdownPreviewView.Coordinator
                sampleDetails += " windowVisible=\(window.isVisible) keyWindow=\(window.isKeyWindow) "
                    + "sameWindow=\(web.window === window) appActive=\(NSApp.isActive) "
                    + "viewportReady=\(coordinator?.viewportIsReady == true) "
                    + "contentInFlight=\(coordinator?.hasContentInFlight == true)"
            }
            throw fail(stage, cause ?? .javascript)
        }
    }

    private func fail(_ stage: Stage, _ cause: Cause, audit: ScrollAuditRejection? = nil) -> Failure {
        Failure(stage: stage, cause: cause,
                description: "stage=\(stage) cause=\(cause.rawValue) input=\(trialInput?.rawValue ?? "direct") "
                    + "role=\(trialRole?.rawValue ?? "none") loading=\(web.isLoading) hit=\(lastHit) "
                    + "presses=\(presses) releases=\(releases) inventory={\(inventoryObservation)} "
                    + "hover={\(hoverObservation)} click={\(clickObservation)} sample={\(sampleDetails)}",
                auditRejection: audit)
    }

    // Passive telemetry is separate from the original window listener and
    // cannot complete a trial. The Event object is the cross-layer identity.
    static let scrollEndTraceScript = """
        function makeScrollEndTrace(owner, root, view) {
          const layers = [0, 0, 0], phases = [0, 0, 0, 0], targets = [0, 0, 0, 0];
          const seen = new WeakMap();
          let unique = 0, shared = 0, repeated = 0, untrusted = 0, wrongPage = 0;
          const samePage = (current, currentRoot) => owner === current && root === currentRoot;
          return {
            observe(event, layer, armed, pressed, scrolled, current, currentRoot) {
              ++layers[layer];
              const bit = 1 << layer;
              const previous = seen.get(event) || 0;
              if (previous & bit) { ++repeated; return; }
              seen.set(event, previous | bit);
              if (previous) {
                if ((previous & (previous - 1)) === 0) ++shared;
                return;
              }
              ++unique;
              if (!event.isTrusted) ++untrusted;
              if (!samePage(current, currentRoot)) ++wrongPage;
              ++phases[!armed ? 0 : !pressed ? 1 : !scrolled ? 2 : 3];
              ++targets[event.target === owner ? 0 : event.target === root ? 1 : event.target === view ? 2 : 3];
            },
            snapshot(armed, current, currentRoot) {
              return {layers, phases, targets, identity: [unique, shared, repeated, untrusted, wrongPage],
                armed, samePage: samePage(current, currentRoot), hasRoot: root !== null};
            }
          };
        }
        """

    private static let viewportRead = """
        () => [scrollY, document.documentElement.scrollHeight, document.documentElement.clientHeight,
               innerWidth, document.documentElement.clientWidth, innerHeight]
        """

    static let hideTrackScript = """
        (() => {
          const viewport = \(viewportRead);
          const before = viewport();
          const style = document.createElement('style');
          style.textContent = ':root { overflow-y: hidden !important; scrollbar-gutter: stable !important }';
          document.head.appendChild(style);
          return [before, viewport()];
        })()
        """

    // The hidden role needs a reserved gutter. A removed scrollbar or an
    // ordinary visible track cannot serve as the no-scroll control.
    static let trackState = """
        (() => {
          const root = document.documentElement;
          if (document.scrollingElement !== root) return 'unproved';
          const style = getComputedStyle(root);
          if (style.scrollbarWidth === 'none' || style.overflowY === 'clip') return 'unproved';
          if (style.overflowY === 'hidden')
            return style.scrollbarGutter === 'stable' ? 'reservedHidden' : 'unproved';
          return 'visible';
        })()
        """

    private var observerScript: String {
        """
        (() => {
          const geometry = \(Self.viewportRead);
          let frames = 0, stable = 0, scrolls = 0, downs = 0, frameGeometry = [], lastFrameTime = 0;
          let lastDown = null, lastScrollY = null;
          const events = [];
          const push = (...event) => {
            events.push([performance.now(), ...event]);
            if (events.length > 30) events.shift();
          };
          addEventListener('scroll', () => { ++scrolls; lastScrollY = scrollY; push('scroll', scrollY); }, {passive:true});
          for (const type of ['pointermove', 'pointerdown', 'pointerup']) {
            addEventListener(type, event => {
              const detail = [event.clientX, event.clientY, event.target?.nodeName, event.target?.id];
              if (type === 'pointerdown') { ++downs; lastDown = detail; }
              push(type, ...detail);
            }, {passive:true, capture:true});
          }
          const frame = (time) => {
            const next = geometry();
            stable = next.every((value, i) => value === frameGeometry[i]) ? stable + 1 : 0;
            frameGeometry = next;
            lastFrameTime = time;
            ++frames;
            requestAnimationFrame(frame);
          };
          requestAnimationFrame(frame);
          let trial = null;
          let releaseY = null;
          const kinds = ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click', 'scroll', 'scrollend'];
          const counts = kinds.map(() => 0), coordinates = [];
          const scrollEndAPI = [document, window, document.documentElement].map(target => 'onscrollend' in target);
          \(Self.scrollEndTraceScript)
          const scrollEndRoot = document.scrollingElement;
          const scrollEndTrace = makeScrollEndTrace(document, scrollEndRoot, window);
          [document, scrollEndRoot, window].forEach((layer, i) => layer?.addEventListener('scrollend', event => {
            scrollEndTrace.observe(event, i, trial !== null, counts[0] === 1, counts[5] > 0, document, document.scrollingElement);
          }, {capture: true, passive: true}));
          const scrollEndTargets = [0, 0, 0, 0];
          let invalid = 0;
          kinds.forEach((kind, index) => addEventListener(kind, event => {
            if (trial === null) return;
            if (!event.isTrusted || (index < 5 && (event.button !== 0 || event.defaultPrevented
                || event.altKey !== (trial === 'option')))
                || (index > 0 && index < 5 && counts[index - 1] !== 1)
                || (index >= 5 && counts[0] !== 1)) invalid++;
            counts[index]++;
            if (index === 6) {
              const target = event.target === document ? 0 : event.target === window ? 1 : 2;
              scrollEndTargets[event.isTrusted ? target : 3]++;
            }
            if (index === 0 || index === 2) coordinates.push(event.clientX, event.clientY);
            // This listener was installed after the fixture. Capture the
            // real position in the same release, before a later scroll can
            // replace it. Invalid, repeated or synthetic input never proves it.
            if (index === 2 && invalid === 0) releaseY = scrollY;
            if (trial === 'sealed' && index < 5) event.stopImmediatePropagation();
          }, {capture: true, passive: true}));
          const box = element => {
            const r = element.getBoundingClientRect();
            return [r.x + scrollX, r.y + scrollY, r.width, r.height];
          };
          const proof = () => trial === null ? null : ({
            events: [...counts], coordinates: [...coordinates], invalid, releaseY, scrollEndTargets: [...scrollEndTargets],
            track: \(Self.trackState),
            writes: trial === 'witness' ? window.__md2TrackWrites?.() : null,
            layout: JSON.stringify([document.body.innerText, box(document.body),
              box(document.querySelector('main') || document.body), devicePixelRatio, visualViewport.scale])
          });
          let button = null, buttonListeners;
          function stopButton() {
            buttonListeners?.abort();
            button = null;
          }
          function armButton(x, y) {
            const target = document.getElementById('body-button');
            const hit = () => !!target?.isConnected && document.elementFromPoint(x,y) === target;
            const counts = [0, 0, 0], positions = [null, null, null];
            let valid = true;
            buttonListeners = new AbortController();
            const options = {capture:true, passive:true, signal:buttonListeners.signal};
            ['pointerdown','pointerup','click'].forEach((kind, index) => addEventListener(kind, event => {
              if (++counts[index] !== 1 || (index && counts[index-1] !== 1) || !event.isTrusted ||
                  event.target !== target || event.button !== 0 || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey ||
                  (index < 2 && (Math.abs(event.clientX-x) > 1 || Math.abs(event.clientY-y) > 1))) valid = false;
              positions[index] = scrollY;
            }, options));
            addEventListener('pagehide', stopButton, options);
            button = () => ({counts, valid, hit:hit(), downY:positions[0], releaseY:positions[1], clickY:positions[2]});
            return start();
          }
          const snapshot = () => ({
            token: '\(pageToken)', url: location.href, ready: document.readyState, geometry: geometry(),
            frames, stable, frameGeometry, lastFrameTime, scrolls, lastScrollY, downs, lastDown, events: [...events],
            visibility: document.visibilityState, scrollEndAPI, proof: proof(), button: button?.(),
            scrollEndTrace: scrollEndTrace.snapshot(trial !== null, document, document.scrollingElement)
          });
          let frameToken = null;
          function start(token) {
            stable = 0;
            frameGeometry = [];
            if (token) {
                frameToken = token;
                const deadline = performance.now() + 3000;
                const report = now => {
                    if (frameToken !== token || now >= deadline) return;
                    window.webkit.messageHandlers.\(PreviewTrackSnapshotReplies.name).postMessage({
                        token, payload: JSON.stringify({value: snapshot(), type: typeof window.__md2TrackProbe})
                    });
                    requestAnimationFrame(report);
                };
                requestAnimationFrame(report);
            }
            return snapshot();
          }
          window.__md2TrackProbe = {
            snapshot, arm: role => { trial = role; return snapshot(); },
            armButton, stopButton, start, stopFrames: token => { if (!token || token === frameToken) frameToken = null; }
          };
          return true;
        })()
        """
    }
}
