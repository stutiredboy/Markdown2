import ApplicationServices
import Foundation

/// All facts in a read belong to one sample. No earlier successful predicate
/// is carried into a later sample.
struct NativeReadiness {
    enum Phase: String {
        case edit, preview, split, menuClose, pinyinFocus, pinyinKeys
        case cancelPrompt, confirmPrompt, reloadPrompt
        case formulaBefore, formulaAfter, favoriteBefore, favoriteAfter
        case pasteSelection, pasteMenu, pasteResult
        case findFocus, findPaste
    }

    enum Fact: String {
        case live, activation, frontmost, windows, window, role, document, source, mounted, preview
        case focusedWindow, focusRead, focus, identity, modeCommand, menuClosed, menuItem, dispatch
        case sheet, cancel, confirm, cancelEnabled, confirmEnabled, sameSheet, keyboard, keyboardArgument, delivered
        case inputSource, selection, keyView, modifiers, sourceValue, notification
        case query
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

struct NativeFindQuery<Field> {
    enum State: String { case waiting, ready, wrongHost, duplicate, replaced }
    private(set) var field: Field?

    mutating func sample(_ fields: [Field], host: Bool, closed: Bool, pressed: Bool,
                         matches: (Field, Field) -> Bool, focused: (Field) -> Bool) -> State {
        guard host else { return .wrongHost }
        guard fields.count < 2 else { return .duplicate }
        guard let current = fields.first else { return field == nil ? .waiting : .replaced }
        if let field, !matches(field, current) { return .replaced }
        field = current
        return closed && pressed && focused(current) ? .ready : .waiting
    }
}

enum NativePasteValue: String {
    case original, target, other, unreadable

    static func classify(_ actual: String?, before: String, after: String) -> Self {
        guard let actual else { return .unreadable }
        if actual.utf16.elementsEqual(after.utf16) { return .target }
        return actual.utf16.elementsEqual(before.utf16) ? .original : .other
    }
}

struct NativePasteDispatch {
    static let requirements: [NativeReadiness.Fact] = [
        .windows, .window, .role, .identity, .document, .source, .preview, .mounted, .focusedWindow, .frontmost,
        .focusRead, .focus, .selection, .sourceValue, .menuItem
    ]
    private(set) var attempts = 0

    mutating func press(_ sample: NativeReadiness, _ perform: () -> AXError) -> AXError? {
        guard attempts == 0, sample.firstFailure(requiring: Self.requirements) == nil else {
            return nil
        }
        attempts += 1
        return perform()
    }
}
