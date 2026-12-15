import XCTest

final class PreviewGUIDiagnosticTests: XCTestCase {
    @MainActor func testTrackReadinessRequiresEveryExistingSampleCondition() {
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
