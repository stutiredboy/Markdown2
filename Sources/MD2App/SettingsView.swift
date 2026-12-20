import AppKit
import MD2Core
import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    /// Invoked when the user confirms restarting to apply a language change.
    var onRequestRelaunch: () -> Void = {}
    @State private var selectedTab: L10nKey = .general
    @State private var recorder = ModeShortcutRecorder.idle
    @State private var confirmsHistoryDeletion = false
    @State private var deletingHistory = false
    @State private var historyDeletionFailed = false

    var body: some View {
        // A title on TabView itself is overridden by the selected tab's name.
        TabView(selection: $selectedTab) {
            Tab(settings.text(.general), systemImage: "gearshape", value: .general) {
                generalSettings
                    .frame(height: 510)
                    .navigationTitle(settings.text(.settingsTitle))
            }
            Tab(settings.text(.writingAndReading), systemImage: "square.and.pencil", value: .writingAndReading) {
                writingSettings
                    .frame(height: 490)
                    .navigationTitle(settings.text(.settingsTitle))
            }
            Tab(settings.text(.markdownAndAcademic), systemImage: "graduationcap", value: .markdownAndAcademic) {
                markdownSettings
                    .frame(height: 392)
                    .navigationTitle(settings.text(.settingsTitle))
            }
            Tab(settings.text(.exportSettings), systemImage: "printer", value: .exportSettings) {
                Form { ExportSettingsSection(settings: settings) }
                    .frame(height: 500)
                    .navigationTitle(settings.text(.settingsTitle))
            }
        }
        .formStyle(.grouped)
        .frame(width: 552)
        .onChange(of: selectedTab) { recorder = .idle }
        // The standard menu bar is built once at launch from the active
        // localization, so a language change needs a restart to re-localize it.
        .onChange(of: settings.language) { _, _ in
            presentLanguageRestartPrompt()
        }
    }

    private var generalSettings: some View {
        Form {
            Section {
                Picker(settings.text(.language), selection: $settings.language) {
                    Text(settings.text(.followSystem)).tag(AppLanguage.system)
                    Text(settings.text(.english)).tag(AppLanguage.english)
                    Text(settings.text(.chineseSimplified)).tag(AppLanguage.zhHans)
                }
                .pickerStyle(.menu)
                modePicker(.defaultOpenMode, selection: $settings.defaultMode)
                modePicker(.newDocumentMode, selection: $settings.newDocumentMode)
            }

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(settings.text(.preferTabsForDocuments), isOn: $settings.preferTabsForDocuments)
                    Toggle(settings.text(.openBlankOnLaunch), isOn: $settings.opensBlankDocumentOnLaunch)
                    Toggle(settings.text(.restoreWindowsOnLaunch), isOn: $settings.restoresWindowsOnLaunch)
                    Toggle(settings.text(.showOutlineByDefault), isOn: $settings.showsOutlineByDefault)
                }
                .toggleStyle(.checkbox)
            }

            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Toggle(settings.text(.historyEnabledSetting), isOn: $settings.keepsLocalHistory)
                            .toggleStyle(.checkbox)
                        Spacer()
                        Button(settings.text(.historyClear)) { confirmsHistoryDeletion = true }
                            .disabled(deletingHistory)
                            .alert(settings.text(.historyClearConfirm), isPresented: $confirmsHistoryDeletion) {
                                Button(settings.text(.historyClearAction), role: .destructive) { deleteHistory() }
                                Button(settings.text(.cancel), role: .cancel) {}
                            }
                    }
                    Text(settings.text(.historySettingDetail))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if historyDeletionFailed {
                        Text(settings.text(.historyClearFailed)).foregroundStyle(.red)
                    }
                }
            }

            Section {
                Picker(settings.text(.imageFileHandling), selection: $settings.imageFileHandling) {
                    Text(settings.text(.imageFileCopy)).tag(ImageFileHandling.copy)
                    Text(settings.text(.imageFileLink)).tag(ImageFileHandling.link)
                }
                .pickerStyle(.menu)
                TextField(settings.text(.attachmentFolder), text: $settings.attachmentFolder)
                    .textFieldStyle(.roundedBorder)
            } footer: {
                Text(settings.text(.attachmentFolderHelp))
            }
        }
    }

    private func modePicker(_ label: L10nKey, selection: Binding<EditorMode>) -> some View {
        Picker(settings.text(label), selection: selection) {
            ForEach(EditorMode.allCases) { mode in
                Text(settings.modeLabel(mode)).tag(mode)
            }
        }
        .pickerStyle(.segmented)
    }

    private var writingSettings: some View {
        Form {
            Section(settings.text(.typography)) {
                Picker(settings.text(.editorFont), selection: $settings.typography.editorFont) {
                    ForEach(DocumentFont.allCases) { font in Text(settings.text(font.label)).tag(font) }
                }
                Picker(settings.text(.readingFont), selection: $settings.typography.readingFont) {
                    ForEach(DocumentFont.allCases) { font in Text(settings.text(font.label)).tag(font) }
                }
                Stepper(value: $settings.typography.fontSize, in: 12...32, step: 1) {
                    Text("\(settings.text(.fontSize)): \(Int(settings.typography.fontSize)) pt")
                }
                ReadingWidthPicker(settings: settings)
                    .accessibilityIdentifier("settings-reading-width")
                HStack {
                    Text("\(settings.text(.zoom)): \(settings.typography.zoomPercent)%")
                    Spacer()
                    Button(settings.text(.zoomOut), action: settings.zoomOut)
                        .disabled(settings.typography.zoom <= 0.5)
                    Button(settings.text(.zoomIn), action: settings.zoomIn)
                        .disabled(settings.typography.zoom >= 2)
                    Button(settings.text(.resetZoom), action: settings.resetZoom)
                }
            }

            Section {
                LabeledContent(settings.text(.lineNumbers)) {
                    HStack(spacing: 16) {
                        Toggle(settings.text(.lineNumbersInEditor), isOn: $settings.showsLineNumbersInEditor)
                        Toggle(settings.text(.lineNumbersInPreview), isOn: $settings.showsLineNumbersInPreview)
                    }
                    .toggleStyle(.checkbox)
                }
            }

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(settings.text(.modeShortcuts)).fontWeight(.medium)
                        Spacer()
                        Button(settings.text(.resetModeShortcuts)) {
                            recorder = .idle
                            settings.resetModeShortcutsToDefaults()
                        }
                    }
                    ForEach([EditorMode.write, .read, .split]) { mode in
                        ModeShortcutRecorderRow(settings: settings, mode: mode, recorder: $recorder)
                    }
                    Text(recorder.message(settings: settings))
                        .font(.caption)
                        .foregroundStyle(recorder.isError ? Color.red : Color.secondary)
                }
            }
        }
        // Assistive actions can change these controls without a mouse or focus event.
        .onChange(of: settings.typography) { recorder.cancel() }
        .onChange(of: settings.showsLineNumbersInEditor) { recorder.cancel() }
        .onChange(of: settings.showsLineNumbersInPreview) { recorder.cancel() }
        .task(id: recorder) {
            guard recorder != .idle else { return }
            let element: NSResponder = NSApp.keyWindow ?? NSApplication.shared
            NSAccessibility.post(element: element, notification: .announcementRequested, userInfo: [
                .announcement: recorder.message(settings: settings),
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ])
            switch recorder {
            case .cancelled, .saved:
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { recorder = .idle }
            default: break
            }
        }
    }

    private var markdownSettings: some View {
        Form {
            Section {
                Toggle(settings.text(.enablesHighlight), isOn: $settings.enablesHighlight)
                Toggle(settings.text(.enablesSuperscript), isOn: $settings.enablesSuperscript)
                Toggle(settings.text(.enablesSubscript), isOn: $settings.enablesSubscript)
            } header: {
                Text(settings.text(.markdownSyntax))
            } footer: {
                Text(settings.text(.subscriptHelp))
            }

            Section {
                Picker(settings.text(.citationStyleLabel), selection: $settings.citationStyle) {
                    Text(settings.text(.citationAuthorYear)).tag(CitationStyle.authorYear)
                    Text(settings.text(.citationNumeric)).tag(CitationStyle.numeric)
                }
                .pickerStyle(.segmented)
                Toggle(settings.text(.numberAllEquations), isOn: $settings.numberAllEquations)
            } header: {
                Text(settings.text(.academic))
            } footer: {
                Text(settings.text(.academicHelp))
            }
        }
    }

    private func deleteHistory() {
        historyDeletionFailed = false
        deletingHistory = true
        Task {
            defer { deletingHistory = false }
            do { try await DocumentHistoryRepository.applicationRepository.removeAll() }
            catch { historyDeletionFailed = true }
        }
    }

    /// Asks whether to restart now so the menu bar picks up the new language.
    /// `AppCommands` has already re-titled the app's own commands; only the
    /// standard AppKit menus need the relaunch.
    private func presentLanguageRestartPrompt() {
        let alert = NSAlert()
        alert.messageText = settings.text(.languageChangedTitle)
        alert.informativeText = settings.text(.languageChangedMessage)
        alert.addButton(withTitle: settings.text(.restartNow))
        alert.addButton(withTitle: settings.text(.restartLater))
        if alert.runModal() == .alertFirstButtonReturn {
            onRequestRelaunch()
        }
    }
}

enum ModeShortcutRecorder: Equatable {
    case idle
    case recording(EditorMode)
    case cancelled
    case saved(EditorMode)
    case invalid(ModeShortcutValidationError)

    mutating func toggle(_ mode: EditorMode) {
        self = self == .recording(mode) ? .cancelled : .recording(mode)
    }

    mutating func cancel() {
        if case .recording = self { self = .cancelled }
    }

    var isError: Bool {
        if case .invalid = self { return true }
        return false
    }

    @MainActor
    func message(settings: AppSettings) -> String {
        switch self {
        case .idle: settings.text(.clickToRecordShortcut)
        case .recording: settings.text(.recordingShortcutHelp)
        case .cancelled: settings.text(.shortcutRecordingCancelled)
        case let .saved(mode):
            String(format: settings.text(.shortcutRecorded), settings.modeLabel(mode),
                   settings.modeShortcuts[mode].symbolDisplayString)
        case let .invalid(error): settings.modeShortcutValidationMessage(error)
        }
    }
}

private struct ModeShortcutRecorderRow: View {
    @ObservedObject var settings: AppSettings
    var mode: EditorMode
    @Binding var recorder: ModeShortcutRecorder

    private var isRecording: Bool { recorder == .recording(mode) }

    var body: some View {
        HStack {
            Text(settings.modeLabel(mode))
            Spacer()
            Button {
                recorder.toggle(mode)
            } label: {
                HStack {
                    if isRecording { Image(systemName: "keyboard") }
                    Text(isRecording ? settings.text(.recordingShortcut) : settings.modeShortcuts[mode].symbolDisplayString)
                }
                .frame(minWidth: 150)
            }
            .buttonStyle(.bordered)
            .overlay {
                if isRecording {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityLabel(String(format: settings.text(.modeShortcutLabel), settings.modeLabel(mode)))
            .accessibilityValue(isRecording ? settings.text(.recordingShortcut) : settings.modeShortcuts[mode].displayString)
            .help(settings.text(isRecording ? .recordingShortcutHelp : .clickToRecordShortcut))
            .background {
                ShortcutCaptureView(isActive: isRecording) { shortcut in
                    guard isRecording else { return }
                    if let error = settings.updateModeShortcut(shortcut, for: mode) {
                        recorder = .invalid(error)
                    } else {
                        recorder = .saved(mode)
                    }
                } onCancel: {
                    // Resigning the old row must not cancel a newly selected row.
                    if isRecording { recorder = .cancelled }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }
}

private struct ShortcutCaptureView: NSViewRepresentable {
    var isActive: Bool
    var onShortcut: (ModeKeyboardShortcut) -> Void
    var onCancel: () -> Void

    func makeNSView(context: Context) -> ShortcutCaptureNSView {
        ShortcutCaptureNSView()
    }

    func updateNSView(_ nsView: ShortcutCaptureNSView, context: Context) {
        nsView.onShortcut = onShortcut
        nsView.onCancel = onCancel
        nsView.setActive(isActive)
    }

    static func dismantleNSView(_ nsView: ShortcutCaptureNSView, coordinator: ()) {
        nsView.setActive(false)
    }
}

final class ShortcutCaptureNSView: NSView {
    var onShortcut: ((ModeKeyboardShortcut) -> Void)?
    var onCancel: (() -> Void)?
    private(set) var isActive = false
    private var clickMonitor: Any?
    var hasClickMonitor: Bool { clickMonitor != nil }

    isolated deinit {
        stopCapture(releaseFocus: false)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { cancel() }
        super.viewWillMove(toWindow: newWindow)
    }

    override var acceptsFirstResponder: Bool { isActive }

    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        if !active {
            stopCapture()
            return
        }

        guard let window else { return }
        isActive = true
        guard window.makeFirstResponder(self) else {
            cancel()
            return
        }
        NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey),
                                               name: NSWindow.didResignKeyNotification, object: window)
        // macOS switches and buttons can be clicked without taking keyboard focus.
        // The capture view fills its button so a second click reaches toggle(_:) intact.
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self] event in
            if let self, event.window === self.window,
               !self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                self.cancel()
            }
            return event
        }
    }

    private func stopCapture(releaseFocus: Bool = true) {
        isActive = false
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
        if releaseFocus, let window, window.firstResponder === self {
            window.makeFirstResponder(nil)
        }
    }

    private func cancel(releaseFocus: Bool = true) {
        guard isActive else { return }
        stopCapture(releaseFocus: releaseFocus)
        onCancel?()
    }

    @objc private func windowResignedKey() {
        cancel()
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { cancel(releaseFocus: false) }
        return resigned
    }

    override func keyDown(with event: NSEvent) {
        if !capture(event) { super.keyDown(with: event) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        capture(event)
    }

    private func capture(_ event: NSEvent) -> Bool {
        guard isActive, window?.firstResponder === self, event.type == .keyDown else { return false }
        if event.keyCode == 53, ModeShortcutModifiers(event.modifierFlags).isEmpty {
            cancel()
            return true
        }
        guard let shortcut = ModeKeyboardShortcut(event: event) else { return false }
        stopCapture()
        onShortcut?(shortcut)
        return true
    }
}

/// Export & print configuration: page size, orientation, margins (presets or
/// custom), page numbers, and header/footer text. Edits flow into
/// `settings.exportProfile`, which persists and is applied to every PDF export
/// and Print.
private struct ExportSettingsSection: View {
    @ObservedObject var settings: AppSettings
    @FocusState private var focusedMargin: ExportProfile.MarginSide?
    @State private var adjustedMargin: Double?

    /// Picker selection that unifies the margin presets with a synthetic "custom"
    /// entry (the model's `.custom` case has associated values a picker can't tag).
    private enum MarginChoice: Hashable {
        case preset(PageMargins.MarginPreset)
        case custom
    }

    var body: some View {
        Section {
            Picker(settings.text(.pageSizeLabel), selection: $settings.exportProfile.pageSize) {
                Text("A4").tag(PageSize.a4)
                Text("Letter").tag(PageSize.letter)
                Text("Legal").tag(PageSize.legal)
            }
            .pickerStyle(.menu)

            Picker(settings.text(.orientationLabel), selection: $settings.exportProfile.orientation) {
                Text(settings.text(.orientationPortrait)).tag(PageOrientation.portrait)
                Text(settings.text(.orientationLandscape)).tag(PageOrientation.landscape)
            }
            .pickerStyle(.segmented)

            Picker(settings.text(.marginsLabel), selection: marginChoice) {
                Text(settings.text(.marginNarrow)).tag(MarginChoice.preset(.narrow))
                Text(settings.text(.marginNormal)).tag(MarginChoice.preset(.normal))
                Text(settings.text(.marginWide)).tag(MarginChoice.preset(.wide))
                Text(settings.text(.marginNone)).tag(MarginChoice.preset(.none))
                Text(settings.text(.marginCustom)).tag(MarginChoice.custom)
            }
            .pickerStyle(.menu)

            if case .custom = settings.exportProfile.margins {
                customMarginFields
            }
        }

        Section {
            Toggle(settings.text(.pageNumbers), isOn: $settings.exportProfile.showsPageNumbers)
            if settings.exportProfile.showsPageNumbers {
                Picker(settings.text(.pageNumberPosition), selection: $settings.exportProfile.pageNumberAlignment) {
                    Text(settings.text(.zoneLeft)).tag(PageZone.left)
                    Text(settings.text(.zoneCenter)).tag(PageZone.center)
                    Text(settings.text(.zoneRight)).tag(PageZone.right)
                }
                .pickerStyle(.segmented)
            }
        }

        Section {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                runningTextRow(.pageHeader, text: $settings.exportProfile.header)
                runningTextRow(.pageFooter, text: $settings.exportProfile.footer)
            }
        } footer: {
            Text(settings.text(.runningTextTokensHelp))
        }
    }

    private var marginChoice: Binding<MarginChoice> {
        Binding(
            get: {
                switch settings.exportProfile.margins {
                case let .preset(preset): return .preset(preset)
                case .custom: return .custom
                }
            },
            set: { choice in
                switch choice {
                case let .preset(preset):
                    settings.exportProfile.margins = .preset(preset)
                case .custom:
                    // Seed custom values from the current resolved insets so the
                    // switch from a preset is visually continuous.
                    let insets = settings.exportProfile.margins.insets
                    settings.exportProfile.margins = .custom(
                        top: insets.top, left: insets.left,
                        bottom: insets.bottom, right: insets.right
                    )
                }
            }
        )
    }

    private var customMarginFields: some View {
        let limits = settings.exportProfile.maximumMarginTotals
        return VStack(alignment: .leading, spacing: 6) {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    marginField(settings.text(.marginTop), side: .top)
                    marginField(settings.text(.marginLeft), side: .left)
                }
                GridRow {
                    marginField(settings.text(.marginBottom), side: .bottom)
                    marginField(settings.text(.marginRight), side: .right)
                }
            }
            if let adjustedMargin {
                Text(String(format: settings.text(.marginAdjusted), adjustedMargin.formatted()))
                    .font(.caption)
            } else {
                Text(String(format: settings.text(.marginLimits), limits.width.formatted(), limits.height.formatted()))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !settings.exportProfile.isGeometryValid {
                Label(settings.text(.reduceMargins), systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .onChange(of: focusedMargin) { adjustedMargin = nil }
        .onChange(of: limits) { adjustedMargin = nil }
    }

    private func marginField(_ label: String, side: ExportProfile.MarginSide) -> some View {
        Group {
            Text(label).accessibilityHidden(true)
            HStack(spacing: 6) {
                TextField(value: marginBinding(side), format: .number) { EmptyView() }
                    .focused($focusedMargin, equals: side)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 64)
                    .accessibilityLabel(String(format: settings.text(.marginFieldLabel), label))
                Text("pt")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
    }

    private func marginBinding(_ side: ExportProfile.MarginSide) -> Binding<Double> {
        func value() -> Double {
            let insets = settings.exportProfile.marginInsets
            switch side {
            case .top: return Double(insets.top)
            case .left: return Double(insets.left)
            case .bottom: return Double(insets.bottom)
            case .right: return Double(insets.right)
            }
        }
        // Swift 6.3 crashes compiling this Binding with a direct function reference.
        return Binding(get: { value() }) { input in
            settings.exportProfile.setCustomMargin(side, to: CGFloat(input))
            // A numeric field keeps showing the typed value until editing ends.
            let applied = value()
            adjustedMargin = applied.formatted() == input.formatted() ? nil : applied
        }
    }

    private func runningTextRow(_ label: L10nKey, text: Binding<RunningText>) -> some View {
        GridRow {
            Text(settings.text(label))
            runningTextField(label, zone: .zoneLeft, text: text.left)
            runningTextField(label, zone: .zoneCenter, text: text.center)
            runningTextField(label, zone: .zoneRight, text: text.right)
        }
        .textFieldStyle(.roundedBorder)
        .labelsHidden()
    }

    private func runningTextField(_ label: L10nKey, zone: L10nKey, text: Binding<String>) -> some View {
        TextField("\(settings.text(label)) \(settings.text(zone))", text: text, prompt: Text(settings.text(zone)))
    }
}
