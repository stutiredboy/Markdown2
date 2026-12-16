import Foundation
import Testing
@testable import MD2App

@MainActor
struct PreviewInteractionContractTests {
    private typealias Click = DirectTrackClick

    @Test func stationaryClickExpiresOnlyAtDeadline() {
        var click = makeClick()
        click.observeButton(sample(tick: 11), at: .milliseconds(40))
        #expect(click.finish(at: .milliseconds(40), deadline: false) == .pending)
        click.observeButton(sample(tick: 13), at: .milliseconds(75))
        #expect(click.finish(at: .milliseconds(75), deadline: false) == .observedStationary)
        click.observeButton(sample(tick: 180), at: .milliseconds(2999))
        #expect(click.finish(at: .milliseconds(2999), deadline: true) == .pending)
        #expect(click.finish(at: .milliseconds(3000), deadline: true) == .rejected(.click, .timeout))

        var missing = makeClick()
        missing.observeButton(sample(tick: 10), at: .milliseconds(10))
        #expect(missing.finish(at: .seconds(3), deadline: true) == .rejected(.click, .trackUnproven))
    }

    @Test func crossingNeedsBothSignals() {
        for (firstY, firstScrolls, nextY, nextScrolls) in [
            (170.0, 8, 170.0, 8),
            (180, 7, 180, 7),
            (152, 8, 152, 8),
            (180, 7, 152, 8),
        ] {
            var click = makeClick()
            click.observeButton(sample(y: firstY, scrolls: firstScrolls, tick: 11), at: .milliseconds(20))
            click.observeButton(sample(y: nextY, scrolls: nextScrolls, tick: 12), at: .milliseconds(40))
            #expect(click.finish(at: .milliseconds(40), deadline: false) == .pending)
            #expect(click.finish(at: .seconds(3), deadline: true) == .rejected(.click, .trackUnproven))
        }
        var noDown = makeClick()
        #expect(noDown.observeTrack(y: 170, scrolls: 8, downs: 4) == nil)
        #expect(noDown.observeTrack(y: 180, scrolls: 8, downs: 4) == .trackUnproven)
        #expect(noDown.observeTrack(y: 240, scrolls: 9, downs: 5) == .trackUnproven)

        var lateCrossing = stationary()
        lateCrossing.observeButton(sample(y: 180, scrolls: 8, tick: 180), at: .milliseconds(2999))
        #expect(lateCrossing.finish(at: .milliseconds(2999), deadline: false) == .advanced(.bodyPointerDown))
        lateCrossing.observeButton(sample(y: 152, scrolls: 9, tick: 181), at: .milliseconds(2999))
        #expect(lateCrossing.finish(at: .milliseconds(2999), deadline: false) == .advanced(.bodyPointerDown))

        for time in [3000, 3001] {
            var click = stationary()
            click.observeButton(sample(y: 180, scrolls: 8, tick: 180), at: .milliseconds(time))
            #expect(click.finish(at: .milliseconds(time), deadline: true) == .rejected(.click, .timeout))
        }
    }

    @Test func incompleteInputNeverProvesStationary() {
        let cases: [(String, Click.Sample)] = [
            ("missing payload", .init(y: 152, scrolls: 7, downs: 5, tick: 11, input: nil)),
            ("missing input", sample(downs: 4, counts: [0, 0, 0])),
            ("no release", sample(counts: [1, 0, 0])),
            ("no click", sample(counts: [1, 1, 0])),
            ("duplicate", sample(counts: [1, 1, 2])),
            ("wrong order", sample(counts: [1, 0, 1])),
            ("wrong object", sample(hit: false)),
            ("wrong coordinates", sample(valid: false)),
            ("untrusted input", sample(valid: false)),
            ("non-finite position", sample(y: .infinity)),
            ("non-finite release", sample(releaseY: .nan)),
            ("no advance in display tick", sample(tick: 10)),
            ("scroll count regressed", sample(scrolls: 6)),
            ("down count regressed", sample(downs: 3)),
            ("release rolled back", sample(releaseY: 185)),
        ]
        for (label, input) in cases {
            var click = makeClick()
            click.observeButton(input, at: .milliseconds(30))
            // Repeat the tick to prove that even a complete click is not a follow-up.
            click.observeButton(input, at: .milliseconds(70))
            #expect(click.finish(at: .seconds(3), deadline: true) == .rejected(.click, .trackUnproven), Comment(rawValue: label))
        }
        var rollback = makeClick()
        rollback.observeButton(sample(releaseY: 180), at: .milliseconds(20))
        rollback.observeButton(sample(tick: 12, releaseY: 180), at: .milliseconds(40))
        #expect(rollback.finish(at: .seconds(3), deadline: true) == .rejected(.click, .trackUnproven))
    }

    @Test func replyAndDeadlineFailuresStayDistinct() throws {
        let sent = ContinuousClock.now
        let deadline = sent + TrackSnapshotReplyPolicy.limit
        for (web, frame, world, name) in [
            (false, true, true, true), (true, false, true, true),
            (true, true, false, true), (true, true, true, false),
        ] {
            #expect(!TrackSnapshotReplyPolicy.matchesSource(web: web, mainFrame: frame, pageWorld: world, name: name))
        }
        #expect(TrackSnapshotReplyPolicy.matchesSource(web: true, mainFrame: true, pageWorld: true, name: true))
        for (token, ms, consumed, expected) in [
            ("current", 599, false, nil), ("current", 600, false, "late"), ("current", 601, false, "late"),
            ("wrong", 599, false, "wrongToken"), ("previous", 1, false, "wrongToken"),
            ("current", 100, true, "duplicate"),
        ] as [(String, Int, Bool, String?)] {
            #expect(TrackSnapshotReplyPolicy.rejection(token: token, expected: "current", received: sent + .milliseconds(ms),
                                                     deadline: deadline, alreadyReceived: consumed) == expected)
        }
        let responses: [Result<Any?, Error>?] = [nil, TrackSnapshotReplyPolicy.payload(NSNull()).map { $0 },
                                                TrackSnapshotReplyPolicy.payload("").map { $0 },
                                                .failure(CocoaError(.coderInvalidValue))]
        for response in responses {
            let cause = TrackSnapshotReplyPolicy.failureCause(response)
            #expect(cause == .javascript)
            var click = stationary()
            click.reject(.init(stage: .click, cause: try #require(cause), description: "snapshot failed"))
            #expect(click.finish(at: .seconds(3), deadline: true) == .rejected(.click, .javascript))
        }
        let accepted = TrackSnapshotReplyPolicy.payload("sample").map { $0 as Any? }
        #expect(TrackSnapshotReplyPolicy.failureCause(accepted) == nil)
        var click = makeClick()
        click.reject(.init(stage: .hover, cause: .hitChanged, description: "route changed"))
        click.reject(.init(stage: .click, cause: .pageChanged, description: "later navigation"))
        #expect(click.finish(at: .seconds(3), deadline: true) == .rejected(.hover, .hitChanged))
        var navigation = stationary()
        navigation.reject(.init(stage: .click, cause: .pageChanged, description: "page changed"))
        #expect(navigation.finish(at: .seconds(3), deadline: true) == .rejected(.click, .pageChanged))
    }

    @Test func findCloseTranslations() {
        #expect(L10n.text(.closeFind, language: .english) == "Close find bar")
        #expect(L10n.text(.closeFind, language: .zhHans) == "关闭查找栏")
    }

    @Test func footnoteHoverEvidence() throws {
        let ready: [String: Any] = [
            "samePage": true, "stable": true, "nearBottom": true, "hit": true, "x": 44, "y": 301,
            "focused": false, "arm": 0, "enters": 0, "enter": 0, "validEnter": false, "focusEnters": 0,
            "attach": 0, "attaches": 0, "detach": 0, "visible": false, "linked": false, "described": false,
            "content": false, "above": false, "dismissal": 0, "scrollAfterDismissal": 0, "advanced": false,
            "tipCount": 0, "diagnostic": ""
        ]
        let shown = ready.merging(["arm": 4, "enters": 1, "enter": 5, "validEnter": true, "attach": 6, "attaches": 1,
                                   "visible": true, "linked": true, "described": true, "content": true,
                                   "above": true, "tipCount": 1]) { _, new in new }
        let closing = shown.merging(["dismissal": 8]) { _, new in new }
        let closed = closing.merging(["scrollAfterDismissal": 9, "advanced": true, "detach": 10, "tipCount": 0,
                                      "linked": false, "described": false, "visible": false]) { _, new in new }

        func decoded(_ base: [String: Any], _ changes: [String: Any] = [:]) throws -> BottomFootnoteEvidence {
            let data = try JSONSerialization.data(withJSONObject: base.merging(changes) { _, new in new })
            return try JSONDecoder().decode(BottomFootnoteEvidence.self, from: data)
        }

        #expect(try decoded(ready).verdict(for: .ready) == .proved)
        #expect(try decoded(ready, ["stable": false]).verdict(for: .ready) == .pending)
        #expect(try decoded(ready, ["hit": false]).verdict(for: .ready) == .failed("bottom reference missed"))
        #expect(try decoded(ready, ["arm": 4]).verdict(for: .armed) == .proved)
        #expect(try decoded(shown, ["enters": 0]).verdict(for: .shown) == .failed("attached without matching mouseover"))
        #expect(try decoded(shown, ["samePage": false]).verdict(for: .shown) == .failed("page replaced"))
        #expect(try decoded(closed, ["detach": 9]).verdict(for: .closed)
                == .failed("footnote disappeared without a new advancing scroll"))
        #expect(try decoded(shown).verdict(for: .shown) == .proved)
        #expect(try decoded(closing).verdict(for: .dismissing) == .proved)
        #expect(try decoded(closed).verdict(for: .closed) == .proved)
        #expect(try decoded(shown, ["focusEnters": 1, "enters": 0]).verdict(for: .shown)
                == .failed("unexpected focus or repeated hover"))
        #expect(try decoded(shown, ["attach": 0, "cancel": "scroll at 80ms before attachment"]).verdict(for: .shown)
                == .failed("scroll at 80ms before attachment"))
        #expect(try decoded(shown, ["detach": 7]).verdict(for: .shown)
                == .failed("footnote disappeared before dismissal scroll"))
        for key in ["content", "above"] {
            #expect(try decoded(shown, [key: false]).verdict(for: .shown) == .failed("unexpected footnote content or placement"))
        }
        #expect(try decoded(closed, ["scrollAfterDismissal": 0]).verdict(for: .closed)
                == .failed("footnote disappeared without a new advancing scroll"))
    }

    @Test func findPressRequiresOneResponse() {
        for raw in [true, false] {
            func proof(calls: Int = 1, before: Int = 0, returned: Int = 1, after: Int = 1,
                       other: Int = 0, target: Bool = true, unmounted: Bool = true) -> FindPressEvidence {
                .init(raw: raw, calls: calls, before: before, atReturn: returned, after: after,
                      otherActions: other, originalTarget: target, unmountedInSameWindow: unmounted)
            }
            #expect(proof().executed)
            #expect(proof(returned: 0).executed)
            #expect(!proof(returned: 0, after: 0).executed)
            #expect(!proof(before: 1).executed)
            #expect(!proof(calls: 0).executed)
            #expect(!proof(calls: 2).executed)
            #expect(!proof(after: 2).executed)
            #expect(!proof(other: 1).executed)
            #expect(!proof(target: false).executed)
            #expect(!proof(unmounted: false).executed)
        }
    }

    @Test func wakeFrameDeadlines() {
        let start = ContinuousClock.now
        func at(_ ms: Int) -> ContinuousClock.Instant { start + .milliseconds(ms) }
        func pipeline() -> WakeFrameDeadline {
            var timing = WakeFrameDeadline(token: "current", started: start, end: at(3000), tick: 10)
            timing.setBaseline(20)
            return timing
        }
        var clock = pipeline()
        let firstAccepted = clock.receive(token: "current", frame: 21, tick: 11, at: at(599))
        #expect(firstAccepted)
        let oldToken = clock.receive(token: "previous", frame: 99, tick: 12, at: at(700))
        #expect(!oldToken)
        let duplicate = clock.receive(token: "current", frame: 21, tick: 12, at: at(800))
        #expect(!duplicate)
        let oldTick = clock.receive(token: "current", frame: 22, tick: 11, at: at(900))
        #expect(!oldTick)
        #expect(clock.received == at(599))
        let nextAccepted = clock.receive(token: "current", frame: 22, tick: 13, at: at(1198))
        #expect(nextAccepted)
        #expect(clock.expiry(at: at(1797)) == nil)
        #expect(clock.expiry(at: at(1798)) == .missing)
        let late = clock.receive(token: "current", frame: 23, tick: 14, at: at(1798))
        #expect(!late)
        let afterLate = clock.receive(token: "current", frame: 24, tick: 15, at: at(1799))
        #expect(!afterLate)
        #expect(clock.expiry(at: at(1799)) == .late)
        #expect(clock.received == at(1198))

        var first = pipeline()
        #expect(first.expiry(at: at(600)) == .missing)
        let firstLate = first.receive(token: "current", frame: 21, tick: 11, at: at(600))
        #expect(!firstLate)
        #expect(first.expiry(at: at(600)) == .late)
        var malformed = pipeline()
        let badPayload = malformed.receive(token: "current", frame: nil, tick: 11, at: at(80))
        #expect(!badPayload)
        let afterBadPayload = malformed.receive(token: "current", frame: 21, tick: 12, at: at(100))
        #expect(!afterBadPayload)
        #expect(malformed.expiry(at: at(101)) == .malformed)

        var total = pipeline()
        for (index, ms) in [500, 1000, 1500, 2000, 2500, 2999].enumerated() {
            let accepted = total.receive(token: "current", frame: 21 + index, tick: 11 + index, at: at(ms))
            #expect(accepted)
        }
        let atOverallDeadline = total.receive(token: "current", frame: 30, tick: 25, at: at(3000))
        #expect(!atOverallDeadline)
        #expect(total.expiry(at: at(3000)) == .late)

        #expect(WakeFrameDeadline.provesWake(y: 152, expected: 152, scrolls: 4, before: 3, lastScrollY: 152,
                                             webStable: false, displayComparisons: 3))
        #expect(!WakeFrameDeadline.provesWake(y: 152, expected: 152, scrolls: 3, before: 3, lastScrollY: 152,
                                              webStable: true, displayComparisons: 3))
        #expect(!WakeFrameDeadline.provesWake(y: 152, expected: 152, scrolls: 4, before: 3, lastScrollY: 160,
                                              webStable: true, displayComparisons: 3))
    }

    @Test func auditRequiresCompletedRejection() {
        typealias Rejection = ScrollAuditRejection
        let counts = [1, 1, 1, 1]
        let writes = Rejection.witness(before: ["scroll": 0], after: ["scroll": 1], completeInput: true)
        #expect(writes == .witnessWrite)
        #expect(writes?.proves(stage: .click, cause: .bodyPointerDown, role: .witness, counts: counts) == true)
        #expect(Rejection.witness(before: nil, after: ["scroll": 1], completeInput: true) == nil)
        #expect(Rejection.witness(before: ["scroll": 1], after: ["scroll": 1], completeInput: true) == nil)
        #expect(Rejection.witness(before: ["scroll": 0], after: ["scroll": 1], completeInput: false) == nil)
        let hidden = Rejection.hidden(violated: true, completeInput: true)
        #expect(hidden?.proves(stage: .click, cause: .trackUnproven, role: .hidden, counts: counts) == true)
        #expect(Rejection.hidden(violated: false, completeInput: true) == nil)
        #expect(Rejection.hidden(violated: true, completeInput: false) == nil)
        #expect(Rejection.final(reviewed: false, verified: false, rolledBackRelease: false) == nil)
        #expect(Rejection.final(reviewed: true, verified: true, rolledBackRelease: false) == nil)
        let rejected = Rejection.final(reviewed: false, verified: true, rolledBackRelease: false)
        #expect(rejected?.proves(stage: .click, cause: .trackUnproven, role: .sealed, counts: counts) == true)
        #expect(rejected?.proves(stage: .wake, cause: .trackUnproven, role: .sealed, counts: counts) == false)
        #expect(rejected?.proves(stage: .click, cause: .javascript, role: .sealed, counts: counts) == false)
        #expect(rejected?.proves(stage: .click, cause: .timeout, role: .sealed, counts: counts) == false)
        #expect(rejected?.proves(stage: .click, cause: .trackUnproven, role: .sealed, counts: [1, 0, 1, 1]) == false)
        let rollback = Rejection.final(reviewed: false, verified: true, rolledBackRelease: true)
        #expect(rollback?.proves(stage: .click, cause: .trackUnproven, role: .ordinary, counts: counts) == true)
        #expect(rollback?.proves(stage: .click, cause: .trackUnproven, role: .option, counts: counts) == false)
    }

    private func makeClick() -> Click {
        .init(baseline: .init(y: 152, scrolls: 7, downs: 4, tick: 10, input: nil), target: 170)
    }

    private func stationary() -> Click {
        var click = makeClick()
        click.observeButton(sample(tick: 11), at: .milliseconds(30))
        click.observeButton(sample(tick: 12), at: .milliseconds(50))
        return click
    }

    private func sample(y: Double = 152, scrolls: Int = 7, downs: Int = 5, tick: Int = 11,
                        counts: [Int] = [1, 1, 1], valid: Bool = true, hit: Bool = true,
                        releaseY: Double = 152) -> Click.Sample {
        .init(y: y, scrolls: scrolls, downs: downs, tick: tick,
              input: .init(counts: counts, valid: valid, hit: hit, downY: counts[0] == 0 ? nil : 152,
                           releaseY: counts[1] == 0 ? nil : releaseY, clickY: counts[2] == 0 ? nil : releaseY))
    }
}
