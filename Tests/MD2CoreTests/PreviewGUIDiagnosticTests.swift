import AppKit
import MD2Core
import SwiftUI
import WebKit
import XCTest
@testable import MD2App

final class PreviewGUIDiagnosticTests: XCTestCase {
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
        func matches(_ rows: [[String]]) throws -> Bool {
            PreviewScrollTrackGroup.digest(try JSONEncoder().encode(rows)) == pinned
        }
        guard chinese.count == 10, english.count == 10 else {
            XCTFail("Unexpected inventory counts: reviewed=\(chinese.count) English=\(english.count)")
            return
        }
        XCTAssertTrue(try matches(chinese), "Chinese image labels reproduce the already-reviewed inventory")
        XCTAssertFalse(try matches(english), "English image labels differ from the already-reviewed inventory")
        XCTAssertEqual(Array(zip(chinese, english).enumerated().compactMap { offset, pair in
            pair.0 == pair.1 ? nil : offset
        }), [1])
        XCTAssertTrue(chinese.map { Array($0.prefix(3)) } == english.map { Array($0.prefix(3)) })
        for change in ["source", "order", "injection", "scope"] {
            var changed = chinese
            switch change {
            case "source": changed[1][3].append(" ")
            case "order": changed.swapAt(1, 2)
            case "injection": changed[1][1] = String(WKUserScriptInjectionTime.atDocumentEnd.rawValue)
            default: changed[1][2] = "all"
            }
            XCTAssertFalse(try matches(changed), change)
        }
    }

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
