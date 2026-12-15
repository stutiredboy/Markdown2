import ApplicationServices
import Foundation

/// All facts in a read belong to one sample. No earlier successful predicate
/// is carried into a later sample.
struct NativeReadiness {
    enum Phase: String {
        case edit, preview, split, menuClose, pinyinFocus, pinyinKeys
        case cancelPrompt, confirmPrompt, reloadPrompt
        case formulaBefore, formulaAfter, favoriteBefore, favoriteAfter
    }

    enum Fact: String {
        case live, activation, frontmost, windows, window, role, document, source, mounted, preview
        case focusedWindow, focusRead, focus, identity, modeCommand, menuClosed, menuItem, dispatch
        case sheet, cancel, confirm, cancelEnabled, confirmEnabled, sameSheet, keyboard, keyboardArgument, delivered
        case inputSource, selection, keyView, modifiers
    }

    enum Status: String {
        case yes, no, unknown, unavailable, stale, ambiguous

        static func matching(_ value: Bool) -> Self { value ? .yes : .no }

        static func ax(_ error: AXError) -> Self {
            switch error {
            case .success: .yes
            case .noValue: .no
            case .invalidUIElement, .invalidUIElementObserver: .stale
            case .attributeUnsupported, .notificationUnsupported, .notImplemented: .unknown
            default: .unavailable
            }
        }
    }

    let phase: Phase
    var facts: [(Fact, Status)] = []

    mutating func add(_ fact: Fact, _ status: Status) { facts.append((fact, status)) }
    mutating func add(_ fact: Fact, _ value: Bool) { add(fact, .matching(value)) }

    func firstFailure(requiring required: [Fact]) -> Fact? {
        required.first { requiredFact in facts.last(where: { $0.0 == requiredFact })?.1 != .yes }
    }

    func report(requiring required: [Fact] = []) {
        let failure = firstFailure(requiring: required)?.rawValue ?? "none"
        let flags = facts.map { "\($0.0.rawValue)=\($0.1.rawValue)" }.joined(separator: " ")
        print("MD2_NATIVE phase=\(phase.rawValue) first=\(failure) \(flags)")
    }
}
