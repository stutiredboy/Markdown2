import ApplicationServices
import XCTest

final class NativeReadinessTests: XCTestCase {
    func testMenuClosureAndCommandConsumptionAreDifferentFacts() {
        var close = NativeReadiness(phase: .menuClose)
        close.add(.dispatch, true)
        close.add(.menuClosed, false)
        XCTAssertEqual(close.firstFailure(requiring: [.dispatch, .menuClosed]), .menuClosed)
        var query = NativeFindQuery<Int>()
        XCTAssertEqual(query.sample([1], host: true, closed: false, pressed: true, matches: ==, focused: { _ in true }), .waiting)
        XCTAssertEqual(query.sample([1], host: true, closed: true, pressed: true, matches: ==, focused: { _ in false }), .waiting)
        XCTAssertEqual(query.sample([1], host: false, closed: true, pressed: true, matches: ==, focused: { _ in true }), .wrongHost)
        XCTAssertEqual(query.sample([1], host: true, closed: true, pressed: false, matches: ==, focused: { _ in true }), .waiting)
        var preview = NativeReadiness(phase: .preview)
        preview.add(.dispatch, true)
        preview.add(.modeCommand, .unknown)
        preview.add(.preview, false)
        XCTAssertEqual(preview.firstFailure(requiring: [.dispatch, .preview]), .preview)
        XCTAssertEqual(preview.firstFailure(requiring: [.dispatch, .modeCommand]), .modeCommand)

        let initial = "A\r\nB"
        let target = "C\r\nD"
        XCTAssertEqual(NativePasteValue.classify(initial, before: initial, after: target), .original)
        XCTAssertEqual(NativePasteValue.classify("X\r\nY", before: initial, after: target), .other)
        XCTAssertEqual(NativePasteValue.classify("C\nD", before: initial, after: target), .other)
        XCTAssertEqual(NativePasteValue.classify("e\u{301}", before: initial, after: "é"), .other)
        XCTAssertEqual(NativePasteValue.classify(nil, before: initial, after: target), .unreadable)
        XCTAssertEqual(NativePasteValue.classify(target, before: initial, after: target), .target)
    }

    func testSourceSamplingRejectsDuplicateWindowReplacementAndForegroundDrift() {
        for failure: NativeReadiness.Fact in [.window, .mounted, .frontmost, .focusRead] {
            let required: [NativeReadiness.Fact] = [.window, .mounted, .frontmost, .focusRead]
            var sample = NativeReadiness(phase: .pinyinFocus)
            for fact in required {
                sample.add(fact, fact == failure ? (fact == .window ? .ambiguous : .unavailable) : .yes)
            }
            XCTAssertEqual(sample.firstFailure(requiring: required), failure)
        }
        XCTAssertEqual(NativeReadiness.Status.ax(.cannotComplete), .unavailable)
        XCTAssertEqual(NativeReadiness.Status.ax(.invalidUIElement), .stale)
        XCTAssertEqual(NativeReadiness.Status.ax(.attributeUnsupported), .unknown)
        XCTAssertEqual(NativeReadiness.Status.ax(.noValue), .no)

        let required = NativePasteDispatch.requirements
        var dispatch = NativePasteDispatch()
        var nativeCalls = 0
        func press() -> AXError { nativeCalls += 1; return .success }
        for (failure, status): (NativeReadiness.Fact, NativeReadiness.Status) in [
            (.selection, .no), (.window, .ambiguous), (.focus, .no), (.preview, .no),
            (.mounted, .stale), (.menuItem, .stale), (.menuItem, .ambiguous)
        ] {
            var sample = NativeReadiness(phase: .pasteMenu)
            for fact in required { sample.add(fact, fact == failure ? status : .yes) }
            XCTAssertNil(dispatch.press(sample, press))
        }
        XCTAssertEqual(nativeCalls, 0)
        var incomplete = NativeReadiness(phase: .pasteMenu)
        incomplete.add(.selection, true)
        XCTAssertNil(dispatch.press(incomplete, press))
        var ready = NativeReadiness(phase: .pasteMenu)
        for fact in required { ready.add(fact, true) }
        XCTAssertEqual(dispatch.press(ready, press), .success)
        XCTAssertEqual(NativePasteValue.classify("old", before: "old", after: "new"), .original)
        XCTAssertEqual(NativePasteValue.classify("new", before: "old", after: "new"), .target)
        XCTAssertNil(dispatch.press(ready, press))
        XCTAssertEqual(nativeCalls, 1)
        XCTAssertEqual(dispatch.attempts, 1)

        var deliveryFailed = NativePasteDispatch()
        XCTAssertEqual(deliveryFailed.press(ready, { .cannotComplete }), .cannotComplete)
        XCTAssertNil(deliveryFailed.press(ready, press))
        XCTAssertEqual(deliveryFailed.attempts, 1)

        var query = NativeFindQuery<Int>()
        var writes = 0
        var presses = 0
        for (fields, focused, expected): ([Int], Bool, NativeFindQuery<Int>.State) in [
            ([1, 2], true, .duplicate), ([], false, .waiting), ([1], false, .waiting),
            ([1], true, .ready), ([2], true, .replaced), ([], false, .replaced)
        ] {
            let state = query.sample(fields, host: true, closed: true, pressed: true, matches: ==, focused: { _ in focused })
            if state == .ready { writes += 1; presses += 1 }
            XCTAssertEqual(state, expected)
        }
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(presses, 1)
    }

    func testSheetReadinessNeverAccumulatesAcrossSamples() {
        let required: [NativeReadiness.Fact] = [.sheet, .cancel, .confirm, .sameSheet, .focus]
        for phase: NativeReadiness.Phase in [.cancelPrompt, .confirmPrompt, .reloadPrompt] {
            for unresolved: NativeReadiness.Fact in [.confirm, .sameSheet, .focus] {
                var sample = NativeReadiness(phase: phase)
                for fact in required { sample.add(fact, fact != unresolved) }
                XCTAssertEqual(sample.firstFailure(requiring: required), unresolved)
            }
            var ready = NativeReadiness(phase: phase)
            for fact in required { ready.add(fact, true) }
            XCTAssertNil(ready.firstFailure(requiring: required))
            ready.add(.sameSheet, false)
            XCTAssertEqual(ready.firstFailure(requiring: required), .sameSheet)
        }
    }
}
