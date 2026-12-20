import Testing
@testable import MD2App

struct EscRoutingTests {
    @Test(arguments: EditorMode.allCases, [false, true])
    func visibleFindBarIsDismissedInEveryMode(mode: EditorMode, hasFindHighlights: Bool) {
        #expect(EscRouting.action(findBarVisible: true, hasFindHighlights: hasFindHighlights, mode: mode) == .dismissFind)
    }

    @Test(arguments: [EditorMode.write, .split])
    func hiddenBarHighlightsClearBeforeAnyModeGesture(mode: EditorMode) {
        #expect(EscRouting.action(findBarVisible: false, hasFindHighlights: true, mode: mode) == .clearFindHighlights)
    }

    @Test(arguments: [false, true])
    func readWithoutFindBarIgnoresEscEvenWithAPendingSourceSearch(hasFindHighlights: Bool) {
        #expect(EscRouting.action(findBarVisible: false, hasFindHighlights: hasFindHighlights, mode: .read) == .none)
    }

    @Test func withoutFindBarOrHighlightsOnlyWriteSwitchesToPreview() {
        #expect(EscRouting.action(findBarVisible: false, hasFindHighlights: false, mode: .write) == .switchToPreview)
        #expect(EscRouting.action(findBarVisible: false, hasFindHighlights: false, mode: .split) == .none)
    }
}
