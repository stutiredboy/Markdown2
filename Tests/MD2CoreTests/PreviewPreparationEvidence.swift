import Foundation

/// Fixed checkpoint labels only. No source text, URLs, or bridge errors leave XCTest.
@MainActor
final class PreviewPreparationEvidence {
    enum Step: String {
        case page, focus, range, isolatedWorld, styleRead, bridge, theme, bytePlan
        case factory, reference, listener
    }
    enum Result: String {
        case ok, rejected, jsError, wrongShape, pageRange, rangeIdentity, href, parent, wrap
        case author, computed, linkComputed, sheetStructure, sheetOrder, sheetRules, interactiveState
        case sheetIdentity
    }

    // Preparation evidence ends before platform pasteboard traffic.
    var emitting = true

    func mark(_ step: Step, _ result: Result, bound: Bool = false) {
        if emitting {
            print("MD2_PREVIEW_CONTEXT step=\(step.rawValue) pass=\(bound ? "recheck" : "initial") result=\(result.rawValue)")
        }
    }
}
