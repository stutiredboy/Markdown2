import XCTest

@MainActor
private final class MountScenario {
    typealias Mount = SupervisedPreviewMount<Int>
    let start = ContinuousClock.now
    var elapsed: Duration = .zero
    var state = Mount.WindowState(page: 1, owned: true, visible: true, ready: true, key: true)
    var activated: [Mount.Activation] = []
    var authorized: [Mount.Activation] = []
    var polls = 0
    lazy var mount = Mount(now: { [unowned self] in start + elapsed })

    func set(page: Int? = 1, owned: Bool = true, visible: Bool = true, ready: Bool = true, key: Bool) {
        state = .init(page: page, owned: owned, visible: visible, ready: ready, key: key)
    }

    func initial() throws {
        try mount.activateInitiallyIfNeeded(state: { state }, check: {}, authorize: { authorized.append($0) },
                                            activate: { activated.append($0) })
    }

    func wait(evaluate: () throws -> Bool, check: () throws -> Void = {},
              authorizing: () throws -> Void = {}, activated didActivate: () -> Void = {}) throws {
        try mount.waitForKey(state: { state }, evaluate: { _ in
            polls += 1
            return try evaluate()
        }, check: check, authorize: { stage in
            authorized.append(stage)
            try authorizing()
        }, activate: { stage in
            activated.append(stage)
            didActivate()
        }, advance: { _ in elapsed += .seconds(1) })
    }
}

@MainActor
final class SupervisedPreviewMountTests: XCTestCase {
    private func fails(_ fault: ClipboardFault, _ operation: () throws -> Void,
                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try operation(), file: file, line: line) {
            XCTAssertEqual($0 as? ClipboardFault, fault, file: file, line: line)
        }
    }

    func testUsesOneActivationAndOnlyFinishesOnALaterKeySample() throws {
        for remedy in [nil, SupervisedPreviewMountActivation.initial, .waiting] {
            let test = MountScenario()
            test.set(key: remedy != .initial)
            try test.initial()
            try test.wait(evaluate: {
                test.set(key: remedy == nil || test.polls == 2)
                return true
            })
            XCTAssertEqual(test.polls, remedy == nil ? 1 : 2)
            XCTAssertEqual(test.activated, remedy.map { [$0] } ?? [])
            XCTAssertEqual(test.authorized, test.activated)
            fails(.reentry) { try test.wait(evaluate: { XCTFail("no remount"); return true }) }
            XCTAssertEqual(test.activated, remedy.map { [$0] } ?? [])
        }
        for early in [true, false] {
            let test = MountScenario()
            test.set(key: !early)
            try test.initial()
            fails(.expired) {
                try test.wait(evaluate: { test.set(key: false); return true })
            }
            XCTAssertEqual(test.activated, [early ? .initial : .waiting])
            XCTAssertEqual(test.polls, 5)
        }
    }

    func testUnreadyOrDifferentWindowCannotTriggerActivation() throws {
        let test = MountScenario()
        try test.initial()
        fails(.expired) {
            try test.wait(evaluate: {
                test.set(ready: test.polls.isMultiple(of: 2), key: false)
                return !test.polls.isMultiple(of: 2)
            })
        }
        XCTAssertTrue(test.activated.isEmpty)
        XCTAssertTrue(test.authorized.isEmpty)
        for change in ["page", "window", "hidden", "authPage", "authWindow", "authLoading"] {
            let test = MountScenario()
            try test.initial()
            fails(.context) {
                try test.wait(evaluate: {
                    test.set(page: change == "page" ? 2 : 1, owned: change != "window",
                             visible: change != "hidden", key: false)
                    return true
                }, authorizing: {
                    test.set(page: change == "authPage" ? 2 : 1, owned: change != "authWindow",
                             ready: change != "authLoading", key: false)
                })
            }
            XCTAssertTrue(test.activated.isEmpty)
        }
    }

    func testRechecksStopAuthorizationAndDeadlineBeforeLateActivation() throws {
        for change in ["denied", "stopped", "lateCallback", "lateAuthorization", "keyDuringAuthorization"] {
            let test = MountScenario()
            try test.initial()
            let operation = {
                try test.wait(evaluate: {
                    test.set(key: test.polls > 1)
                    if change == "lateCallback" { test.elapsed = .seconds(5) }
                    return true
                }, check: {
                    if change == "stopped", test.polls == 1 { throw ClipboardFault.stopped }
                }, authorizing: {
                    if change == "denied" { throw ClipboardFault.context }
                    if change == "lateAuthorization" { test.elapsed = .seconds(5) }
                    if change == "keyDuringAuthorization" { test.set(key: true) }
                })
            }
            if change == "keyDuringAuthorization" {
                try operation()
                XCTAssertEqual(test.polls, 2)
            } else {
                fails(change == "denied" ? .context : change == "stopped" ? .stopped : .expired, operation)
                XCTAssertEqual(test.polls, 1)
            }
            XCTAssertTrue(test.activated.isEmpty)
        }
        let test = MountScenario()
        try test.initial()
        try test.wait(evaluate: { test.set(key: test.polls == 2); return true }, activated: {
            self.fails(.reentry) { try test.wait(evaluate: { XCTFail("nested wait"); return true }) }
            self.fails(.reentry) { try test.initial() }
        })
        XCTAssertEqual(test.activated, [.waiting])
    }

    func testResponderAndOrdinaryEntryKeepTheirExistingChecks() throws {
        var requested = 0
        let ask: () -> Bool = { requested += 1; return true }
        fails(.context) {
            try NarrowPreviewGUITests.setPreviewResponder(authorize: {}, request: { false },
                ownsFocus: { XCTFail("failed request cannot use focus"); return true })
        }
        fails(.context) {
            try NarrowPreviewGUITests.setPreviewResponder(authorize: {}, request: ask, ownsFocus: { false })
        }
        fails(.stopped) {
            try NarrowPreviewGUITests.setPreviewResponder(authorize: { throw ClipboardFault.stopped },
                request: ask, ownsFocus: { XCTFail("stopped before responder"); return true })
        }
        try NarrowPreviewGUITests.setPreviewResponder(authorize: nil, request: ask,
            ownsFocus: { XCTFail("ordinary entry keeps the original responder checks"); return false })
        XCTAssertEqual(requested, 2)
        let test = MountScenario()
        try test.initial()
        try test.wait(evaluate: { true })
        test.set(key: false)
        fails(.reentry) { try test.wait(evaluate: { XCTFail("focus loss after mount cannot remount"); return true }) }
        XCTAssertTrue(test.activated.isEmpty)
    }
}
