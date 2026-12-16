import AppKit
import Combine
import MD2Core
import SwiftUI

struct MarkdownPasteCommand {
    static let plainShortcut = ModeKeyboardShortcut(key: "v", modifiers: [.command, .option, .shift])
}

/// SwiftUI commands observe AppKit focus and pasteboard type changes. This
/// instance belongs to the app, so opening the first document updates menus.
@MainActor
final class MarkdownPasteCommandState: ObservableObject {
    @Published private(set) var canPlainText = false
    @Published private(set) var canMarkdown = false
    @Published private(set) var canTable = false
    var responder: () -> NSResponder? = { NSApp?.keyWindow?.firstResponder }
    var types: () -> Set<NSPasteboard.PasteboardType> = { Set(NSPasteboard.general.types ?? []) }
    private var observations: [AnyCancellable] = []

    init(observe: Bool = true) {
        guard observe else { return }
        startObserving()
        refresh()
    }

    func startObserving(_ hub: NotificationCenter = .default,
                        mainMenu: @escaping @MainActor () -> AnyObject? = { NSApp?.mainMenu }) {
        guard observations.isEmpty else { return }
        // didUpdate covers field-editor focus and menu tracking, which don't
        // necessarily change the key/main window. No clipboard data is read.
        let names = [NSApplication.didUpdateNotification, NSWindow.didBecomeKeyNotification,
                     NSWindow.didResignKeyNotification, NSWindow.willCloseNotification,
                     NSTextView.didChangeSelectionNotification, NSMenu.didBeginTrackingNotification]
        observations = names.map { name in
            hub.publisher(for: name).sink { [weak self] note in
                let sender = (note.object as AnyObject?).map(ObjectIdentifier.init)
                MainActor.assumeIsolated {
                    let tracking = name == NSMenu.didBeginTrackingNotification
                    if tracking {
                        guard let root = mainMenu(), sender == ObjectIdentifier(root) else { return }
                    }
                    self?.refresh(mainMenuTracking: tracking)
                }
            }
        }
    }

    func refresh(mainMenuTracking: Bool = false) {
        let input = responder(), available = types()
        let plain: Bool, rich: Bool
        if let source = input as? MarkdownSourceTextView {
            plain = source.markdownPasteController.canPerform
            rich = plain
        } else if let native = input as? NSTextView {
            plain = native.isEditable && !native.hasMarkedText()
            rich = false
        } else { plain = false; rich = false }
        let nextPlain = plain && available.contains(.string)
        let nextMarkdown = rich && !available.isDisjoint(with: [.string, .html, .rtf])
        let nextTable = rich && available.contains(.string)
        #if DEBUG
        let before = MarkdownPasteMenuObservation.Options(plain: canPlainText, markdown: canMarkdown, table: canTable)
        #endif
        if canPlainText != nextPlain { canPlainText = nextPlain }
        if canMarkdown != nextMarkdown { canMarkdown = nextMarkdown }
        if canTable != nextTable { canTable = nextTable }
        #if DEBUG
        if mainMenuTracking {
            recordMenuRefresh(input: input, qualified: plain, available: available, before: before)
        }
        #endif
    }
    func perform(_ kind: MarkdownPaste.Kind) {
        refresh()
        guard let input = responder() else { return }
        // Never ask AppKit to continue searching past the focused native field
        // into a source editor elsewhere in the responder chain.
        if let source = input as? MarkdownSourceTextView {
            switch kind {
            case .plainText: if canPlainText { source.pasteAsPlainText(nil) }
            case .markdown: if canMarkdown { source.pasteAsMarkdown(nil) }
            case .table: if canTable { source.pasteAsTable(nil) }
            }
        } else if kind == .plainText, canPlainText, let native = input as? NSTextView {
            native.pasteAsPlainText(nil)
        }
    }

    #if DEBUG
    private var menuSequence: UInt64 = 0
    private lazy var menuRecord = MarkdownPasteMenuObservation.fixtureRecordURL()

    private func recordMenuRefresh(input: NSResponder?, qualified: Bool,
                                   available: Set<NSPasteboard.PasteboardType>,
                                   before: MarkdownPasteMenuObservation.Options) {
        guard let menuRecord else { return }
        let target: MarkdownPasteMenuObservation.Target
        switch input {
        case is MarkdownSourceTextView: target = .source
        case is NSTextView: target = .native
        case nil: target = .none
        default: target = .other
        }
        menuSequence += 1
        let observation = MarkdownPasteMenuObservation(pid: ProcessInfo.processInfo.processIdentifier,
            sequence: menuSequence, hasKeyWindow: NSApp?.keyWindow != nil, target: target, qualified: qualified,
            hasString: available.contains(.string), hasHTML: available.contains(.html), hasRTF: available.contains(.rtf),
            before: before, after: .init(plain: canPlainText, markdown: canMarkdown, table: canTable))
        do {
            try JSONEncoder().encode(observation).write(to: menuRecord, options: .atomic)
        } catch {
            // The test reports unknown when no fresh record is available.
            self.menuRecord = nil
        }
    }
    #endif
}

#if DEBUG
struct MarkdownPasteMenuObservation: Codable {
    enum Target: String, Codable { case source, native, other, none }
    struct Options: Codable {
        let plain: Bool
        let markdown: Bool
        let table: Bool
    }

    static let filename = "paste-menu-refresh.json"
    static let fixtureParts = ["gui-paste-menu", "gui-paste-source", "gui-paste-table"]
    let pid: Int32
    let sequence: UInt64
    let hasKeyWindow: Bool
    let target: Target
    let qualified: Bool
    let hasString: Bool
    let hasHTML: Bool
    let hasRTF: Bool
    let before: Options
    let after: Options

    static func fixtureRecordURL() -> URL? {
        let env = ProcessInfo.processInfo.environment
        let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let root = bundle.deletingLastPathComponent()
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let prefix = "RecentDocumentsMenuGUITests-"
        guard Bundle.main.bundleIdentifier == "dev.codex.md2.recent-documents-guard",
              env["MD2_RUN_GUI_TESTS"] == "1", fixtureParts.contains(env["MD2_GUI_PART"] ?? ""),
              bundle.lastPathComponent == "Markdown2.app",
              root.deletingLastPathComponent().path == temporary.path,
              root.lastPathComponent.hasPrefix(prefix),
              UUID(uuidString: String(root.lastPathComponent.dropFirst(prefix.count))) != nil else { return nil }
        return root.appendingPathComponent(filename)
    }
}
#endif

struct MarkdownPasteCommandButtons: View {
    @ObservedObject var state: MarkdownPasteCommandState
    @ObservedObject var settings: AppSettings
    var body: some View {
        Button(settings.text(.pasteAsPlainText)) { state.perform(.plainText) }
            .keyboardShortcut("v", modifiers: [.command, .option, .shift])
            .disabled(!state.canPlainText)
        Button(settings.text(.pasteAsMarkdown)) { state.perform(.markdown) }
            .disabled(!state.canMarkdown)
        Button(settings.text(.pasteAsTable)) { state.perform(.table) }
            .disabled(!state.canTable)
    }
}
