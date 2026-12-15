import ApplicationServices
import XCTest

final class NativeReadinessTests: XCTestCase {
    func testMenuClosureAndCommandConsumptionAreDifferentFacts() {
        var close = NativeReadiness(phase: .menuClose)
        close.add(.dispatch, true)
        close.add(.menuClosed, false)
        XCTAssertEqual(close.firstFailure(requiring: [.dispatch, .menuClosed]), .menuClosed)
        var preview = NativeReadiness(phase: .preview)
        preview.add(.dispatch, true)
        preview.add(.modeCommand, .unknown)
        preview.add(.preview, false)
        XCTAssertEqual(preview.firstFailure(requiring: [.dispatch, .preview]), .preview)
        XCTAssertEqual(preview.firstFailure(requiring: [.dispatch, .modeCommand]), .modeCommand)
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
