import AppKit
import Foundation
import SwiftUI

struct ModeShortcutModifiers: OptionSet, Codable, Hashable {
    let rawValue: Int

    static let command = ModeShortcutModifiers(rawValue: 1 << 0)
    static let option = ModeShortcutModifiers(rawValue: 1 << 1)
    static let control = ModeShortcutModifiers(rawValue: 1 << 2)
    static let shift = ModeShortcutModifiers(rawValue: 1 << 3)

    init(rawValue: Int) {
        self.rawValue = rawValue
    }

    init(_ flags: NSEvent.ModifierFlags) {
        var modifiers: ModeShortcutModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        self = modifiers
    }

    var eventModifiers: EventModifiers {
        var modifiers = EventModifiers()
        if contains(.command) { modifiers.insert(.command) }
        if contains(.option) { modifiers.insert(.option) }
        if contains(.control) { modifiers.insert(.control) }
        if contains(.shift) { modifiers.insert(.shift) }
        return modifiers
    }

    var displayParts: [String] {
        var parts: [String] = []
        if contains(.command) { parts.append("Command") }
        if contains(.option) { parts.append("Option") }
        if contains(.control) { parts.append("Control") }
        if contains(.shift) { parts.append("Shift") }
        return parts
    }
}

struct ModeKeyboardShortcut: Codable, Hashable {
    var key: String
    var modifiers: ModeShortcutModifiers

    init(key: String, modifiers: ModeShortcutModifiers) {
        self.key = Self.normalizedKey(key) ?? key.lowercased()
        self.modifiers = modifiers
    }

    init?(event: NSEvent) {
        guard event.type == .keyDown,
              let rawKey = Self.normalizedKey(event.charactersIgnoringModifiers ?? event.characters ?? "") else {
            return nil
        }
        key = rawKey
        modifiers = ModeShortcutModifiers(event.modifierFlags)
    }

    static func command(_ key: String) -> ModeKeyboardShortcut {
        ModeKeyboardShortcut(key: key, modifiers: [.command])
    }

    var displayString: String {
        (modifiers.displayParts + [keyDisplayName]).joined(separator: "-")
    }

    var symbolDisplayString: String {
        var symbols = ""
        if modifiers.contains(.control) { symbols += "⌃" }
        if modifiers.contains(.option) { symbols += "⌥" }
        if modifiers.contains(.shift) { symbols += "⇧" }
        if modifiers.contains(.command) { symbols += "⌘" }
        switch key {
        case "space": return symbols + "␣"
        case "tab": return symbols + "⇥"
        case "escape": return symbols + "⎋"
        case "return": return symbols + "↩"
        case "delete": return symbols + "⌫"
        default: return symbols + keyDisplayName
        }
    }

    var keyEquivalent: KeyEquivalent {
        switch key {
        case "space":
            .space
        case "tab":
            .tab
        case "escape":
            .escape
        case "return":
            .return
        case "delete":
            .delete
        default:
            KeyEquivalent(Character(key))
        }
    }

    var isWellFormed: Bool {
        !modifiers.isEmpty && Self.normalizedKey(key) != nil
    }

    private var keyDisplayName: String {
        switch key {
        case "space": "Space"
        case "tab": "Tab"
        case "escape": "Escape"
        case "return": "Return"
        case "delete": "Delete"
        default: key.uppercased()
        }
    }

    private static func normalizedKey(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        switch raw {
        case " ":
            return "space"
        case "\t":
            return "tab"
        case "\u{1B}":
            return "escape"
        case "\r", "\n":
            return "return"
        case "\u{7F}":
            return "delete"
        default:
            let lowercased = raw.lowercased()
            if ["space", "tab", "escape", "return", "delete"].contains(lowercased) {
                return lowercased
            }
            guard lowercased.count == 1 else { return nil }
            // AppKit reports arrows, function keys and Forward Delete as private-use
            // scalars. Check every scalar, including invisible parts of a single grapheme.
            for (index, scalar) in lowercased.unicodeScalars.enumerated() {
                let properties = scalar.properties
                guard !properties.isDefaultIgnorableCodePoint else { return nil }
                switch properties.generalCategory {
                case .privateUse, .control, .format, .surrogate, .unassigned,
                     .spaceSeparator, .lineSeparator, .paragraphSeparator:
                    return nil
                case .nonspacingMark, .spacingMark, .enclosingMark:
                    guard index > 0 else { return nil }
                default:
                    break
                }
            }
            return lowercased
        }
    }
}

struct ModeShortcutAssignment: Identifiable, Hashable {
    var mode: EditorMode
    var shortcut: ModeKeyboardShortcut

    var id: EditorMode {
        mode
    }
}

struct ModeShortcutConfiguration: Codable, Equatable {
    var edit: ModeKeyboardShortcut
    var preview: ModeKeyboardShortcut
    var sideBySide: ModeKeyboardShortcut

    static let `default` = ModeShortcutConfiguration(
        edit: ModeKeyboardShortcut(key: "1", modifiers: [.control, .command]),
        preview: ModeKeyboardShortcut(key: "2", modifiers: [.control, .command]),
        sideBySide: ModeKeyboardShortcut(key: "3", modifiers: [.control, .command])
    )

    subscript(mode: EditorMode) -> ModeKeyboardShortcut {
        get {
            switch mode {
            case .write:
                edit
            case .read:
                preview
            case .split:
                sideBySide
            }
        }
        set {
            switch mode {
            case .write:
                edit = newValue
            case .read:
                preview = newValue
            case .split:
                sideBySide = newValue
            }
        }
    }

    var assignments: [ModeShortcutAssignment] {
        [
            ModeShortcutAssignment(mode: .write, shortcut: edit),
            ModeShortcutAssignment(mode: .read, shortcut: preview),
            ModeShortcutAssignment(mode: .split, shortcut: sideBySide)
        ]
    }
}

enum ModeShortcutValidationError: Equatable {
    case malformed
    case duplicate(existingMode: EditorMode)
    case appCommand(L10nKey)
    case systemReserved(L10nKey)
}

enum ModeShortcutValidator {
    /// An app update may reserve a shortcut previously assigned to a mode.
    /// Keep all unaffected assignments, even if they use another mode's default.
    static func restoring(_ stored: ModeShortcutConfiguration) -> ModeShortcutConfiguration {
        var result = stored
        for binding in stored.assignments {
            guard let error = validate(binding.shortcut, for: binding.mode, in: stored) else { continue }
            guard case .appCommand = error else { return .default }
            let standard = ModeShortcutConfiguration.default
            let candidates = [standard[binding.mode]] + standard.assignments.map(\.shortcut)
            guard let free = candidates.first(where: {
                validate($0, for: binding.mode, in: result) == nil
            }) else { return .default }
            result[binding.mode] = free
        }
        return result
    }

    static func validate(
        _ shortcut: ModeKeyboardShortcut,
        for mode: EditorMode,
        in configuration: ModeShortcutConfiguration
    ) -> ModeShortcutValidationError? {
        guard shortcut.isWellFormed else {
            return .malformed
        }

        for assignment in configuration.assignments where assignment.mode != mode {
            if assignment.shortcut == shortcut {
                return .duplicate(existingMode: assignment.mode)
            }
        }

        if let title = appCommandConflicts[shortcut]
            ?? MarkdownFormatCommand.items.first(where: { $0.shortcut == shortcut })?.title {
            return .appCommand(title)
        }

        if let reason = systemReservedReason(for: shortcut) {
            return .systemReserved(reason)
        }

        return nil
    }

    static func isValidConfiguration(_ configuration: ModeShortcutConfiguration) -> Bool {
        configuration.assignments.allSatisfy { assignment in
            validate(assignment.shortcut, for: assignment.mode, in: configuration) == nil
        }
    }

    private static let appCommandConflicts: [ModeKeyboardShortcut: L10nKey] = [
        .command("+"): .zoomIn,
        .command("="): .zoomIn,
        .init(key: "=", modifiers: [.command, .shift]): .zoomIn,
        .init(key: "+", modifiers: [.command, .shift]): .zoomIn,
        .command("-"): .zoomOut,
        .init(key: "0", modifiers: [.command, .option]): .resetZoom,
        .command("n"): .new,
        .command("o"): .open,
        .init(key: "o", modifiers: [.command, .shift]): .openFolder,
        .init(key: "p", modifiers: [.command, .shift]): .folderQuickOpen,
        .init(key: "t", modifiers: [.command, .shift]): .reopenClosed,
        .command("s"): .save,
        .command("w"): .close,
        .command("p"): .print,
        .command("f"): .find,
        .init(key: "f", modifiers: [.command, .option]): .findReplace,
        .command("g"): .findNext,
        .init(key: "g", modifiers: [.command, .shift]): .findPrevious,
        .command(","): .preferences,
        .command("a"): .selectAll,
        .command("c"): .copy,
        .command("v"): .paste,
        MarkdownPasteCommand.plainShortcut: .pasteAsPlainText,
        .command("x"): .cut,
        .command("z"): .undo,
        .init(key: "z", modifiers: [.command, .shift]): .redo
    ]

    private static func systemReservedReason(for shortcut: ModeKeyboardShortcut) -> L10nKey? {
        switch (shortcut.modifiers, shortcut.key) {
        case (.command, "space"): .systemSpotlight
        case (.command, "tab"): .systemAppSwitcher
        case (.command, "`"): .systemWindowCycle
        case (.command, "h"): .systemHide
        case (.command, "m"): .systemMinimize
        case (.command, "q"): .systemQuit
        case ([.command, .option], "escape"): .systemForceQuit
        case ([.command, .shift], let key) where ["3", "4", "5"].contains(key): .systemScreenshot
        case (.control, "1"..."9"): .systemSpaces
        default: nil
        }
    }
}
