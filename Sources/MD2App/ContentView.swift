import AppKit
import Foundation
import MD2Core
import SwiftUI
import WebKit

enum FrontMatterMetadataVisibility {
    static func hasDisplayableFrontMatter(in markdown: String) -> Bool {
        !FrontMatterReader.fields(in: markdown).isEmpty
    }
}

enum DocumentLayoutMetrics {
    static let defaultWindowWidth: CGFloat = 980
    static let splitEditorMinWidth: CGFloat = 360
    static let splitPreviewMinWidth: CGFloat = 420
    static let outlineSidebarWidth: CGFloat = 230
    static let splitChromeReserveWidth: CGFloat = 36
    static let nonSplitMinWidth: CGFloat = 720
    static let splitMinWidth = splitEditorMinWidth + splitPreviewMinWidth + splitChromeReserveWidth

    static func minimumWindowWidth(mode: EditorMode) -> CGFloat {
        mode == .split ? splitMinWidth : nonSplitMinWidth
    }

    static func widthWithSidebar(mode: EditorMode) -> CGFloat {
        minimumWindowWidth(mode: mode) + outlineSidebarWidth
    }
}

/// Publish only breakpoint crossings during live resize. Knowing which modes
/// fit also makes a mode switch at an unchanged window width synchronous.
enum DocumentSidebarCapacity {
    case none, singlePane, allModes

    init(width: CGFloat) {
        if width >= DocumentLayoutMetrics.widthWithSidebar(mode: .split) {
            self = .allModes
        } else if width >= DocumentLayoutMetrics.widthWithSidebar(mode: .read) {
            self = .singlePane
        } else {
            self = .none
        }
    }

    func fits(_ mode: EditorMode) -> Bool {
        self == .allModes || (self == .singlePane && mode != .split)
    }
}

/// How much text the document toolbar shows at a window width. It depends on
/// the width alone, so switching mode never reflows the labels. The widths are
/// measured for English, the wider language, with the metadata button showing.
enum DocumentToolbarDensity: Equatable {
    /// Controls with adaptive labels show their text.
    case full
    /// Secondary controls use icons. Open and Save keep just their text.
    case reduced
    /// The mode picker drops to icons as well.
    case compact

    // Allow for the two preview controls and AppKit's grouped button insets.
    static let fullMinWidth: CGFloat = 1300
    static let reducedMinWidth: CGFloat = 960

    init(windowWidth: CGFloat) {
        if windowWidth >= Self.fullMinWidth {
            self = .full
        } else if windowWidth >= Self.reducedMinWidth {
            self = .reduced
        } else {
            self = .compact
        }
    }

    var showsSecondaryText: Bool { self == .full }
    var showsModeText: Bool { self != .compact }
}

/// Keep both file actions readable alongside the mode names at the default width.
private struct FileActionLabel: ViewModifier {
    let density: DocumentToolbarDensity

    func body(content: Content) -> some View {
        if density == .full {
            content.labelStyle(.titleAndIcon)
        } else {
            content.labelStyle(.titleOnly)
        }
    }
}

/// Toolbars only honor the built-in label styles, so a label that collapses
/// with the window has to switch between them rather than use a custom style.
struct CollapsibleToolbarLabel<Expanded: LabelStyle>: ViewModifier {
    let showsTitle: Bool
    let expanded: Expanded

    func body(content: Content) -> some View {
        if showsTitle {
            content.labelStyle(expanded)
        } else {
            content.labelStyle(.iconOnly)
        }
    }
}

enum SplitEditSyncGate {
    static let editSuppressionWindow: TimeInterval = 0.85

    static func suppressionDeadline(afterEditAt date: Date) -> Date {
        date.addingTimeInterval(editSuppressionWindow)
    }

    static func allowsPreviewDrivenEditorSync(now: Date, suppressUntil: Date) -> Bool {
        now >= suppressUntil
    }
}

enum OutlineMoveDirection {
    case up
    case down
}

/// Esc dismisses an open Find bar first. With the bar closed, source
/// highlights from Cmd-G take precedence over the Write → Read gesture.
enum EscAction: Equatable {
    case dismissFind
    case clearFindHighlights
    case switchToPreview
    case none
}

enum EscRouting {
    static func action(findBarVisible: Bool, hasFindHighlights: Bool, mode: EditorMode) -> EscAction {
        if findBarVisible {
            return .dismissFind
        }
        if hasFindHighlights && mode != .read {
            return .clearFindHighlights
        }
        return mode == .write ? .switchToPreview : .none
    }
}

enum OutlineKeyboardNavigation {
    static func selectedID(
        after move: OutlineMoveDirection,
        in headings: [Heading],
        currentID: String?
    ) -> String? {
        guard !headings.isEmpty else { return nil }
        guard let currentID,
              let currentIndex = headings.firstIndex(where: { $0.id == currentID }) else {
            return move == .up ? headings.last?.id : headings.first?.id
        }

        switch move {
        case .up:
            return headings[max(0, currentIndex - 1)].id
        case .down:
            return headings[min(headings.count - 1, currentIndex + 1)].id
        }
    }
}

struct ContentView: View {
    @ObservedObject var document: DocumentStore
    @ObservedObject var settings: AppSettings
    @ObservedObject private var contentState: DocumentWindowContentState
    @State private var mode: EditorMode
    @State private var showsOutline: Bool
    @State private var compactSidebarMode: EditorMode?
    @State private var sidebarCapacity = DocumentSidebarCapacity.none
    @State private var showsFrontMatterMetadata = false
    @State private var toolbarDensity = DocumentToolbarDensity(windowWidth: DocumentLayoutMetrics.defaultWindowWidth)
    /// Latest top-visible source line reported by the editor — the cached
    /// fallback when a live capture is unavailable at switch time.
    @State private var editorAnchorLine = 1
    /// Last reported location, used when a live preview capture is unavailable.
    private var previewAnchor: ViewportAnchor? {
        get { contentState.previewAnchor }
        nonmutating set { contentState.previewAnchor = newValue }
    }
    @State private var suspendedFolderPreview: (identity: UUID, anchor: ViewportAnchor)?
    /// Returning from a passive preview restores the source's exact wrapped row.
    /// Read navigation takes precedence, and edits invalidate the UTF-16 offset.
    @State private var sourceBeforeRead: (anchor: ViewportAnchor, revision: Int)?
    @State private var outlineSourceLine = 1
    /// Keep an explicitly chosen heading selected across the preview's own
    /// jump and layout reports. A nearby child heading may enter the viewport
    /// anchor band even though the reader has not scrolled it themselves.
    @State private var clickedOutlineHeadingID: String?
    @State private var previewOutlineMargin: (snapshot: OutlinePreviewSnapshot, width: CGFloat)?
    @State private var editorSelection: EditorSelection?
    @State private var previewSelection: String?
    @State private var selectionStats: SelectionStats?
    /// On-demand readers for the *live* outgoing surface, so a switch right
    /// after a scroll uses the current viewport rather than a stale callback.
    @State private var editorViewport = EditorViewportReader()
    @State private var previewViewport = PreviewViewportReader()
    /// True while a Read→Write switch waits for the preview's async anchor
    /// capture, so repeated requests cannot race each other.
    @State private var isCapturingPreviewAnchor = false
    /// Edit-mode find/replace bar state (write mode).
    @State private var editorFindVisible = false
    /// Closing Find hides its paint but keeps the index for Cmd-G.
    @State private var showsEditorFindHighlights = false
    @State private var editorFindShowsReplace = false
    /// Last user query belongs to the document, independent of bar visibility.
    @State private var lastFindQuery = ""
    @State private var editorFindQuery = ""
    @State private var editorFindReplacement = ""
    @State private var editorFindFocusToken = UUID()
    @State private var editorFindNavigation: FindCommand?
    @State private var editorReplaceCommand: FindReplaceCommand?
    @State private var editorSurfaceFocusToken: UUID?
    @State private var editorMatchTotal = 0
    @State private var editorMatchIndex = 0
    /// Preview-mode find bar state (read mode).
    @State private var previewFindVisible = false
    @State private var previewFindQuery = ""
    @State private var previewFindFocusToken = UUID()
    @State private var previewFindNavigation: FindCommand?
    @State private var previewSurfaceFocusToken: UUID?
    @State private var initialSurfaceFocusToken = UUID()
    @State private var previewFocusState = PreviewFocusState()
    @State private var formulaSheet = PreviewFormulaSheet()
    @State private var formulaFocus: (revision: Int, line: Int)?
    @State private var previewMatchTotal = 0
    @State private var previewMatchIndex = 0
    /// Side by Side: the pane that most recently had user interaction, so a
    /// menu-driven Find routes to the surface the user is actually working in.
    @State private var focusedPane: SplitPane = .editor
    /// Reported find-field focus is the fallback when no native field is active.
    @State private var focusedFindPane: SplitPane?
    /// Side by Side scroll-sync driver: the pane currently driving the other.
    /// While set, the follower's settle-time anchor reports are ignored so the
    /// two panes cannot oscillate against each other.
    @State private var splitSyncSource: SplitPane?
    @State private var isScrollSyncPaused = false
    /// Invalidates delayed entry alignment and outstanding resume captures.
    @State private var scrollSyncSession = UUID()
    /// Re-armed every time a pane drives the sync; the matching delayed reset is
    /// the only one that clears `splitSyncSource`.
    @State private var splitSyncToken = UUID()
    /// Re-armed while the user is editing in Side by Side. Render/layout anchor
    /// reports from the preview during this window are consequences of editing,
    /// not preview scroll gestures, so they must never move the editor.
    @State private var suppressPreviewDrivenEditorSyncUntil = Date.distantPast
    private let onOpen: () -> Void
    /// Opens a local Markdown file the user clicked in the preview, routed up
    /// to the app delegate's open-in-window path.
    private let onOpenMarkdownLink: (URL) -> Void
    private let onOpenCreatedCopy: (DocumentCopyReceipt) -> Void
    private var findDialogEntranceAnimation: Animation { .easeOut(duration: 0.20) }
    private var findDialogExitAnimation: Animation { .easeIn(duration: 0.15) }
    private var findDialogTransition: AnyTransition {
        .asymmetric(
            insertion: .move(edge: .top).combined(with: .opacity),
            removal: .move(edge: .top).combined(with: .opacity)
        )
    }

    init(
        document: DocumentStore,
        settings: AppSettings,
        onOpen: @escaping () -> Void,
        onOpenMarkdownLink: @escaping (URL) -> Void = { _ in },
        onOpenCreatedCopy: @escaping (DocumentCopyReceipt) -> Void = { _ in },
        contentState: DocumentWindowContentState = DocumentWindowContentState()
    ) {
        self.document = document
        self.settings = settings
        self.onOpen = onOpen
        self.onOpenMarkdownLink = onOpenMarkdownLink
        self.onOpenCreatedCopy = onOpenCreatedCopy
        self.contentState = contentState
        _mode = State(initialValue: settings.presentationMode(isFileBacked: document.fileURL != nil))
        _showsOutline = State(initialValue: settings.showsOutlineByDefault)
    }

    private var statusBar: some View {
        DocumentStatusBar(
            showsEditorPosition: usesEditorSelection, editorSelection: editorSelection,
            stats: document.rendered.stats, selectionStats: selectionStats, url: document.fileURL,
            format: document.fileFormat, settings: settings, convertingFormat: document.convertingFormat,
            conversionStoppedForSourceChange: document.conversionStoppedForSourceChange,
            cancelConversion: document.cancelConversion,
            canReviewExternalConflict: document.canReviewExternalConflict, reviewExternalConflict: document.reviewExternalConflict,
            remoteImages: remoteResourceNotice(at: .statusBar)
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            DocumentCopyNotice(flow: document.copyFlow, settings: settings, onOpen: onOpenCreatedCopy)
            remoteResourceNotice(at: .banner)
            // The current sidebar must not set AppKit's window minimum. Measure
            // the allocated width even while resizing past the collapse threshold.
            GeometryReader { _ in
                HStack(spacing: 0) {
                    sidebar
                    editorSurface
                }
            }

            Divider()
            statusBar
        }
        .background { remoteResourceNotice(at: .banner).sheetAnchor }
        .frame(minWidth: DocumentLayoutMetrics.minimumWindowWidth(mode: mode), minHeight: 540)
        .onGeometryChange(for: DocumentSidebarCapacity.self) { geometry in
            DocumentSidebarCapacity(width: geometry.size.width)
        } action: { capacity in
            sidebarCapacity = capacity
            if capacity.fits(mode) { compactSidebarMode = nil }
        }
        .onChange(of: contentState.sidebarRevealRequest, initial: true) { _, request in
            // A newly selected folder tab can receive Quick Open or tree focus
            // before SwiftUI has mounted its first sidebar host.
            if request != nil { revealSidebar() }
        }
        .onGeometryChange(for: DocumentToolbarDensity.self) { geometry in
            DocumentToolbarDensity(windowWidth: geometry.size.width)
        } action: { density in
            toolbarDensity = density
        }
        .onDisappear { formulaSheet.dismiss() }
        .task(id: selectedContent) {
            selectionStats = nil
            guard let selection = selectedContent else { return }
            do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
            let features = settings.inlineFeatures
            let worker = Task.detached(priority: .utility) { () -> SelectionStats? in
                guard !Task.isCancelled else { return nil }
                switch selection {
                case .markdown(let fragments):
                    let renderer = MarkdownRenderer()
                    let config = RenderConfig(inlineFeatures: features)
                    var words = 0
                    var characters = 0
                    for fragment in fragments {
                        guard !Task.isCancelled else { return nil }
                        let stats = renderer.render(fragment, config: config, assetMode: .appScheme).stats
                        words += stats.words
                        characters += stats.characters
                    }
                    return SelectionStats(words: words, characters: characters)
                case .renderedHTML(let html):
                    let stats = DocumentStats(plainText: RenderedPlainText.extract(from: html))
                    return SelectionStats(words: stats.words, characters: stats.characters)
                }
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, let result else { return }
            selectionStats = result
        }
        .onChange(of: document.documentIdentity) { _, _ in
            formulaSheet.dismiss()
            formulaFocus = nil
            suspendedFolderPreview = nil
            sourceBeforeRead = nil
            editorAnchorLine = 1
            previewAnchor = nil
            splitSyncSource = nil
            scrollSyncSession = UUID()
            outlineSourceLine = 1
            clickedOutlineHeadingID = nil
            previewOutlineMargin = nil
            editorSelection = nil
            previewSelection = nil
            selectionStats = nil
            document.editorSession.find.reset()
            showsEditorFindHighlights = false
            lastFindQuery = ""
            editorFindQuery = ""
            previewFindQuery = ""
            document.showsFormattingTargetNotice = false
            applyDefaultPresentation()
            showsFrontMatterMetadata = false
            dismissEditorFind()
            dismissPreviewFind()
        }
        .onChange(of: document.remoteResourceContextToken) { _, _ in
            // A new preview page has no record of the outgoing page's scroll.
            if mode == .read { sourceBeforeRead = nil }
        }
        .onChange(of: suspendsFolderPreview) { _, isSuspended in
            if isSuspended {
                previewOutlineMargin = nil
                if mode != .write, let previewAnchor {
                    suspendedFolderPreview = (document.documentIdentity, previewAnchor)
                }
            } else {
                defer { suspendedFolderPreview = nil }
                if let suspendedFolderPreview, suspendedFolderPreview.identity == document.documentIdentity,
                   document.previewJumpAnchor == nil, document.jumpHeadingID == nil, document.jumpFraction == nil {
                    document.previewJumpAnchor = suspendedFolderPreview.anchor
                }
            }
        }
        .onChange(of: mode) { _, _ in
            compactSidebarMode = nil
            if mode != .read {
                formulaSheet.dismiss()
                formulaFocus = nil
            }
            setEditorFindQuery(lastFindQuery)
            previewFindQuery = lastFindQuery
            clickedOutlineHeadingID = nil
            editorSelection = nil
            previewSelection = nil
            selectionStats = nil
            dismissEditorFind()
            dismissPreviewFind()
        }
        .onChange(of: settings.typography) { _, typography in
            if let previewOutlineMargin, previewOutlineMargin.snapshot.typography != typography {
                self.previewOutlineMargin = nil
            }
        }
        .onChange(of: canShowFloatingOutline) { _, eligible in
            if !eligible, previewOutlineMargin != nil { previewOutlineMargin = nil }
        }
        .onReceive(contentState.surfaceDidFocus) { pane in
            if mode == .split { focusedPane = pane }
        }
        .onChange(of: document.findCommand) { _, command in
            handleFindCommand(command)
        }
        .onChange(of: document.modeCommand) { _, command in
            handleModeCommand(command)
        }
        .onChange(of: contentState.editorFocusRequest, initial: true) { _, request in
            guard request != nil else { return }
            if mode == .read {
                previewSurfaceFocusToken = UUID()
            } else {
                focusedPane = .editor
                editorSurfaceFocusToken = UUID()
            }
        }
        .onChange(of: document.pendingExternalReload) { _, token in
            guard token != nil else { return }
            captureAnchorForExternalReload()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidUndoChange, object: document.undoManager)) { _ in
            keepPreviewPositionAcrossHistoryChange()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidRedoChange, object: document.undoManager)) { _ in
            keepPreviewPositionAcrossHistoryChange()
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    let show = !sidebarVisible
                    if let folderSidebar = contentState.folderSidebar {
                        folderSidebar.isVisible = show
                    } else {
                        showsOutline = show
                    }
                    if show { revealSidebar() } else { compactSidebarMode = nil }
                } label: {
                    Label(sidebarToggleTitle, systemImage: "sidebar.left")
                }
                .modifier(CollapsibleToolbarLabel(showsTitle: toolbarDensity.showsSecondaryText, expanded: .titleAndIcon))
                .accessibilityLabel(sidebarToggleTitle)
                .accessibilityIdentifier("document-sidebar-toggle")
                .help(sidebarToggleTitle)

                // Two independent scopes, so this is a menu rather than a single
                // toggle: one button could only express one of them, and would
                // have to overwrite the other (or guess, in Side by Side where
                // both panes are visible). It writes the same preferences the
                // Settings window does, so the two can never disagree.
                Menu {
                    Toggle(
                        settings.text(.lineNumbersInEditor),
                        isOn: $settings.showsLineNumbersInEditor
                    )
                    Toggle(
                        settings.text(.lineNumbersInPreview),
                        isOn: $settings.showsLineNumbersInPreview
                    )
                } label: {
                    Label(settings.text(.lineNumbers), systemImage: "list.number")
                }
                .modifier(CollapsibleToolbarLabel(showsTitle: toolbarDensity.showsSecondaryText, expanded: .titleAndIcon))
                .accessibilityLabel(settings.text(.lineNumbers))
                .help(settings.text(.lineNumbersHelp))

                if mode != .write {
                    Menu {
                        ReadingWidthPicker(settings: settings)
                            .pickerStyle(.inline)
                            .labelsHidden()
                    } label: {
                        Label(settings.text(.readingWidth), systemImage: "arrow.left.and.right")
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityLabel(settings.text(.readingWidth))
                    .accessibilityIdentifier("document-reading-width")
                    .help(settings.text(.readingWidthHelp))
                }

                if mode == .split {
                    let title = settings.text(isScrollSyncPaused ? .resumeSynchronizedScrolling : .pauseSynchronizedScrolling)
                    Button(action: toggleScrollSynchronization) {
                        Label(title, systemImage: isScrollSyncPaused ? "play.circle.fill" : "pause.circle")
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityLabel(title)
                    .accessibilityIdentifier("document-scroll-sync-toggle")
                    .help(title)
                }
            }

            // The toolbar overflows from its trailing end, so the mode picker
            // sits left of Open and Save to be the last of them to go. The
            // metadata button is on the group's leading end because the group
            // is anchored to the trailing edge: it comes and goes with the mode,
            // and anywhere else it would slide the picker out from under the
            // pointer that just switched mode.
            ToolbarItemGroup(placement: .primaryAction) {
                if mode != .write, hasDisplayableFrontMatter {
                    Button {
                        showsFrontMatterMetadata.toggle()
                    } label: {
                        Label(
                            showsFrontMatterMetadata ? settings.text(.hideMetadata) : settings.text(.showMetadata),
                            systemImage: "info.circle"
                        )
                    }
                    .modifier(CollapsibleToolbarLabel(showsTitle: toolbarDensity.showsSecondaryText, expanded: .titleAndIcon))
                    .accessibilityLabel(
                        showsFrontMatterMetadata ? settings.text(.hideMetadata) : settings.text(.showMetadata)
                    )
                    .help(showsFrontMatterMetadata ? settings.text(.hideMetadata) : settings.text(.showMetadata))
                }

                Picker(
                    settings.text(.mode),
                    selection: Binding(get: { mode }, set: { requestMode($0) })
                ) {
                    modeSegment(settings.text(.write), systemImage: "pencil")
                        .tag(EditorMode.write)
                    modeSegment(settings.text(.sideBySide), systemImage: "rectangle.split.2x1")
                        .tag(EditorMode.split)
                    modeSegment(settings.text(.read), systemImage: "doc.richtext")
                        .tag(EditorMode.read)
                }
                .pickerStyle(.segmented)
                .modifier(CollapsibleToolbarLabel(showsTitle: toolbarDensity.showsModeText, expanded: .titleOnly))
                .accessibilityLabel(settings.text(.mode))
                .help(settings.modePickerHelp)

                Button {
                    onOpen()
                } label: {
                    Label(settings.text(.open), systemImage: "folder")
                }
                .modifier(FileActionLabel(density: toolbarDensity))
                .accessibilityLabel(settings.text(.open))
                .help(settings.text(.open))

                Button {
                    document.save()
                } label: {
                    Label(settings.text(.save), systemImage: "square.and.arrow.down")
                }
                .modifier(FileActionLabel(density: toolbarDensity))
                .accessibilityLabel(settings.text(.save))
                .help(settings.text(.save))
            }
        }
        .alert(item: $document.alert) { alert in
            Alert(
                title: Text(alert.message),
                message: Text(alert.detail),
                dismissButton: .default(Text(settings.text(.ok)))
            )
        }
    }

    @ViewBuilder
    private var sidebar: some View {
        if let folderSidebar = contentState.folderSidebar {
            if sidebarVisible {
                VStack(spacing: 0) {
                    Picker(settings.text(.showSidebar), selection: Binding(
                        get: { folderSidebar.section },
                        set: { folderSidebar.section = $0 }
                    )) {
                        Text(settings.text(.folderSidebarFiles)).tag(FolderSidebarState.Section.files)
                        Text(settings.text(.outline)).tag(FolderSidebarState.Section.outline)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityIdentifier("folder-sidebar-section")
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                    .padding(.bottom, 4)

                    if folderSidebar.section == .files {
                        FolderSidebarHost(sidebar: folderSidebar)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if showsLeftOutline {
                        outlineSidebar(showsTitle: false)
                    }
                }
                .frame(width: DocumentLayoutMetrics.outlineSidebarWidth)
                .background(.regularMaterial)
                Divider()
            }
        } else if showsLeftOutline {
            outlineSidebar(showsTitle: true)
            Divider()
        }
    }

    private var sidebarFits: Bool { sidebarCapacity.fits(mode) }

    private var sidebarVisible: Bool {
        let requested = contentState.folderSidebar?.isVisible ?? showsOutline
        return requested && (sidebarFits || compactSidebarMode == mode)
    }

    private var showsLeftOutline: Bool {
        let folderSidebar = contentState.folderSidebar
        return FloatingOutlineLayout.showsLeftOutline(
            standaloneOutline: sidebarVisible,
            folderSection: folderSidebar?.section,
            folderSidebarVisible: sidebarVisible
        )
    }

    private var selectedOutlineHeadingID: String? {
        clickedOutlineHeadingID ?? document.rendered.outline.heading(atOrAbove: outlineSourceLine)?.id
    }

    private var canShowFloatingOutline: Bool {
        FloatingOutlineLayout.isEligible(
            mode: mode, hasHeadings: !document.rendered.outline.isEmpty,
            showsLeftOutline: showsLeftOutline, readingWidth: settings.typography.readingWidth
        )
    }

    private func selectOutlineHeading(_ heading: Heading, animated: Bool = false) {
        clickedOutlineHeadingID = heading.id
        outlineSourceLine = heading.line
        if mode == .read { sourceBeforeRead = nil }
        document.jump(to: heading, animated: animated)
    }

    private func outlineSidebar(showsTitle: Bool) -> some View {
        OutlineSidebar(
            headings: document.rendered.outline,
            selectedHeadingID: selectedOutlineHeadingID,
            settings: settings,
            width: DocumentLayoutMetrics.outlineSidebarWidth,
            showsTitle: showsTitle,
            onSelect: { selectOutlineHeading($0) }
        )
    }

    private var sidebarToggleTitle: String {
        if contentState.folderSidebar != nil {
            return settings.text(sidebarVisible ? .hideSidebar : .showSidebar)
        }
        return settings.text(sidebarVisible ? .hideOutline : .showOutline)
    }

    /// A segment ignores `accessibilityLabel` and is announced by its image's
    /// description. A plain symbol would describe itself, in the system language
    /// rather than the app's, so the image carries the mode's name.
    private func modeSegment(_ title: String, systemImage: String) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(nsImage: NSImage(systemSymbolName: systemImage, accessibilityDescription: title) ?? NSImage())
        }
    }

    private func applyDefaultPresentation() {
        mode = settings.presentationMode(isFileBacked: document.fileURL != nil)
        if contentState.folderSidebar == nil {
            if mode != .write { previewSurfaceFocusToken = UUID() }
        } else if contentState.editorFocusRequest == nil {
            // Opening the first file may reuse the starter window. Its new
            // surface must leave the folder tree in command of the keyboard.
            editorSurfaceFocusToken = nil
            previewSurfaceFocusToken = nil
        }
        showsOutline = settings.showsOutlineByDefault
    }

    private var hasDisplayableFrontMatter: Bool {
        FrontMatterMetadataVisibility.hasDisplayableFrontMatter(in: document.text)
    }

    private var showsFrontMatterInPreview: Bool {
        hasDisplayableFrontMatter && showsFrontMatterMetadata
    }

    private var suspendsFolderPreview: Bool {
        document.remoteResourcePolicy == .allowRemoteImages
            && document.remoteImageOverride != .allow
            && !contentState.isFolderPreviewSelected
    }

    private func remoteResourceNotice(at placement: RemoteResourceNotice.Placement) -> RemoteResourceNotice {
        RemoteResourceNotice(document: document, settings: settings, contentState: contentState, placement: placement)
    }

    private func revealSidebar() {
        guard mode == .split else {
            compactSidebarMode = sidebarFits ? nil : mode
            return
        }
        let requiredWidth = DocumentLayoutMetrics.widthWithSidebar(mode: .split)
        guard let window = contentState.window, window.frame.width < requiredWidth else { return }
        // Reserve real window space before mounting both minimum-width panes
        // and Files. A SwiftUI layout proposal can exceed the window frame.
        var frame = window.frame
        frame.size.width = requiredWidth
        if let screen = window.screen, frame.maxX > screen.visibleFrame.maxX {
            frame.origin.x = max(screen.visibleFrame.minX, screen.visibleFrame.maxX - requiredWidth)
        }
        window.setFrame(frame, display: true)
    }

    private func handleModeCommand(_ command: ModeCommand?) {
        guard let command else { return }
        requestMode(command.mode)
    }

    /// The document's backing file changed externally and the store wants to
    /// reload in place: capture the live viewport anchor of the surface the
    /// user is looking at (same machinery as a mode switch) and hand it back,
    /// so the refreshed content lands where the user was reading.
    private func captureAnchorForExternalReload() {
        switch mode {
        case .write, .split:
            var anchor = editorAnchorForPreview()
            // The disk revision will use a different UTF-16 coordinate space.
            anchor.editorPosition = nil
            document.completeExternalReload(anchor: anchor)
        case .read:
            previewViewport.currentAnchor { fresh in
                document.completeExternalReload(anchor: previewAnchorForEditor(fresh: fresh))
            }
        }
    }

    /// Undo and redo work in Read mode too (the history is the document's), but
    /// there the preview re-renders with a full page load that would land at the
    /// top. Pin the reload to where the reader was, as a checkbox toggle does.
    private func keepPreviewPositionAcrossHistoryChange() {
        guard mode == .read, let previewAnchor else { return }
        document.previewJumpAnchor = previewAnchor
    }

    private func handleEditorEscape(hasFindHighlights: Bool) {
        switch EscRouting.action(
            findBarVisible: editorFindVisible,
            hasFindHighlights: showsEditorFindHighlights && hasFindHighlights,
            mode: mode
        ) {
        case .dismissFind:
            dismissEditorFind(refocusEditor: true)
        case .clearFindHighlights:
            showsEditorFindHighlights = false
        case .switchToPreview:
            requestMode(.read)
        case .none:
            break
        }
    }

    /// Esc pressed in the preview page: closes a visible preview find bar and
    /// reports whether the key was consumed (an unconsumed Esc stays available
    /// to the system, e.g. exiting full screen).
    private func handlePreviewEscape() -> Bool {
        guard EscRouting.action(
            findBarVisible: previewFindVisible, hasFindHighlights: false, mode: mode
        ) == .dismissFind else {
            return false
        }
        dismissPreviewFind(refocusPreview: true)
        return true
    }

    /// Dispatches a find action from the menu to the active surface.
    private func handleFindCommand(_ command: FindCommand?) {
        guard let command else { return }
        defer { document.findCommand = nil }

        switch mode {
        case .write:
            handleEditorFindAction(command.action)
        case .read:
            handlePreviewFindAction(command.action)
        case .split:
            // A field's actual native owner outranks asynchronously reported
            // focus/scroll history, including an unchanged query just refocused.
            let target = NativeFindFocus.pane(in: document.editorSession.textView?.window)
                ?? focusedFindPane ?? focusedPane
            if target == .preview {
                handlePreviewFindAction(command.action)
            } else {
                handleEditorFindAction(command.action)
            }
        }
    }

    private func handleEditorFindAction(_ action: FindCommand.Action) {
        document.editorSession.revealSelectionOnNextHost = false
        showsEditorFindHighlights = true
        focusedPane = .editor
        document.showsFormattingTargetNotice = false
        switch action {
        case .show:
            showEditorFind(showsReplace: false)
        case .showReplace:
            showEditorFind(showsReplace: true)
        case .next, .previous:
            if !lastFindQuery.isEmpty {
                setEditorFindQuery(lastFindQuery)
                editorFindNavigation = FindCommand(action)
            } else {
                showEditorFind(showsReplace: editorFindShowsReplace)
            }
        case .search:
            // Produced only by the find bar's Return, which routes directly to
            // the editor through `editorFindNavigation`; the menu never emits it.
            break
        }
    }

    private func showEditorFind(showsReplace: Bool) {
        if !editorFindVisible { document.editorSession.find.rememberSelection(in: document.editorSession.textView) }
        setEditorFindQuery(lastFindQuery)
        if !showsReplace, document.editorSession.find.usesRegex {
            document.editorSession.find.invalidateRegexReplacement()
        }
        document.editorSession.find.isSourceFindVisible = true
        withAnimation(findDialogEntranceAnimation) {
            editorFindVisible = true
            editorFindShowsReplace = showsReplace
        }
        editorFindFocusToken = UUID()
    }

    private func requestEditorReplacement(_ action: FindReplaceCommand.Action) {
        guard let editor = document.editorSession.textView else { return }
        let snapshot = FindReplacementSnapshot(query: editorFindQuery, replacement: editorFindReplacement,
                                                textView: editor, find: document.editorSession.find)
        editorReplaceCommand = FindReplaceCommand(action, snapshot: snapshot)
    }

    private func dismissEditorFind(refocusEditor: Bool = false) {
        document.editorSession.find.isSourceFindVisible = false
        if focusedFindPane == .editor { focusedFindPane = nil }
        if editorFindVisible {
            showsEditorFindHighlights = false
            withAnimation(findDialogExitAnimation) {
                editorFindVisible = false
            }
        }
        editorFindNavigation = nil
        editorReplaceCommand = nil
        if document.editorSession.find.usesRegex { document.editorSession.find.invalidateRegexReplacement() }
        if refocusEditor {
            editorSurfaceFocusToken = UUID()
        }
    }

    private func handlePreviewFindAction(_ action: FindCommand.Action) {
        focusedPane = .preview
        // Transfer an explicit Read search to the incoming editor. A passive
        // Write → Read → Write round trip must leave the source unhighlighted.
        if mode == .read { showsEditorFindHighlights = true }
        switch action {
        case .show, .showReplace:
            // Replace is unavailable in preview; both just open the find bar.
            showPreviewFind()
        case .next, .previous:
            if !lastFindQuery.isEmpty {
                previewFindQuery = lastFindQuery
                previewFindNavigation = FindCommand(action)
            } else {
                showPreviewFind()
            }
        case .search:
            // Produced only by the find bar's Return, which routes directly to
            // the preview through `previewFindNavigation`; the menu never emits it.
            break
        }
    }

    private func showPreviewFind() {
        previewFindQuery = lastFindQuery
        previewFindVisible = true
        previewFindFocusToken = UUID()
    }

    private func dismissPreviewFind(refocusPreview: Bool = false) {
        // Mode changes call this with the destination mode already set. Entering
        // Read or closing Find there clears the flag. Leaving Read with an
        // active search carries it into the editor.
        if mode == .read { showsEditorFindHighlights = false }
        if focusedFindPane == .preview { focusedFindPane = nil }
        previewFindVisible = false
        previewFindNavigation = nil
        if refocusPreview {
            previewSurfaceFocusToken = UUID()
        }
    }

    private func updateFindFieldFocus(_ pane: SplitPane, editing: Bool) {
        if editing {
            focusedFindPane = pane
            focusedPane = pane
        } else if focusedFindPane == pane {
            focusedFindPane = nil
        }
    }

    /// Only the pane the user searches drives query changes in Side by Side.
    /// The other pane adopts the last query on Find/navigation or a mode switch.
    private func findQueryBinding(for pane: SplitPane) -> Binding<String> {
        Binding(
            get: { pane == .editor ? editorFindQuery : previewFindQuery },
            set: { query in
                focusedPane = pane
                if query != lastFindQuery { document.editorSession.find.replacementCount = nil }
                lastFindQuery = query
                if pane == .editor {
                    document.editorSession.revealSelectionOnNextHost = false
                    document.showsFormattingTargetNotice = false
                    setEditorFindQuery(query)
                }
                else { previewFindQuery = query }
            }
        )
    }

    private func setEditorFindQuery(_ query: String) {
        let find = document.editorSession.find
        if find.usesRegex, !(editorFindQuery as NSString).isEqual(to: query) {
            find.invalidateRegexResults()
            find.replacementCount = nil
        }
        editorFindQuery = query
    }

    private var editorReplacementBinding: Binding<String> {
        Binding(get: { editorFindReplacement }, set: { replacement in
            let find = document.editorSession.find
            if find.usesRegex, !(editorFindReplacement as NSString).isEqual(to: replacement) {
                find.invalidateRegexReplacement()
                find.replacementCount = nil
            }
            editorFindReplacement = replacement
        })
    }

    /// Localized "i of n" match status, "No results", or empty when idle.
    private var previewStatusText: String {
        if document.editorSession.find.previewUnavailable { return settings.text(.findPreviewUnavailable) }
        return matchStatusText(query: previewFindQuery, total: previewMatchTotal, index: previewMatchIndex)
    }

    private var editorStatusText: String {
        if document.editorSession.find.usesRegex, editorMatchTotal > 0, editorMatchIndex == 0 {
            return String(format: settings.text(.findRegexMatchCount), editorMatchTotal)
        }
        return matchStatusText(query: editorFindQuery, total: editorMatchTotal, index: editorMatchIndex)
    }

    private func matchStatusText(query: String, total: Int, index: Int) -> String {
        if query.isEmpty { return "" }
        if total == 0 { return settings.text(.noResults) }
        return String(format: settings.text(.matchStatus), index, total)
    }

    /// Switches mode, first resolving the outgoing view's viewport anchor to a
    /// target on the incoming view. The anchor is captured fresh from the live
    /// outgoing surface at request time (the cached scroll callback is only the
    /// fallback), and is set on `document` *before* `mode` flips, so the
    /// freshly-created destination view already knows where to land when it
    /// loads — critical for the preview, whose page load can be slow when
    /// heavy diagram/math engines are inlined.
    private func requestMode(_ newMode: EditorMode) {
        guard newMode != mode else { return }
        // The destination surface reads `rendered` (outline, body) as it mounts;
        // start the latest render without blocking the mode transition.
        Task { await document.flushPendingRender() }

        if mode == .read || (mode == .split && isScrollSyncPaused && newMode == .read) {
            // A paused preview may be reading a different section. Keep that
            // section when expanding it to Read, just as when leaving Read.
            let outgoing = mode
            guard !isCapturingPreviewAnchor else { return }
            isCapturingPreviewAnchor = true
            let identity = document.documentIdentity
            previewViewport.currentPosition { fresh in
                isCapturingPreviewAnchor = false
                guard mode == outgoing, document.documentIdentity == identity else { return }
                let anchor: ViewportAnchor
                if outgoing == .read, let sourceBeforeRead, sourceBeforeRead.revision == document.sourceLineRevision,
                   fresh?.movedFromAnchor != true {
                    anchor = sourceBeforeRead.anchor
                } else {
                    anchor = previewAnchorForEditor(fresh: fresh?.anchor)
                }
                deliver(anchor: anchor, to: newMode)
            }
        } else {
            deliver(anchor: editorAnchorForPreview(), to: newMode)
        }
    }

    /// Publishes the anchor for the incoming view and flips the mode. The
    /// single-target jump bindings are cleared so a leftover outline/find jump
    /// can never override the fresher viewport anchor. Each direction has its
    /// own anchor binding: the outgoing surface's final `updateNSView` pass
    /// must not be able to consume the incoming surface's target.
    private func deliver(anchor: ViewportAnchor, to newMode: EditorMode) {
        sourceBeforeRead = newMode == .read ? (anchor, document.sourceLineRevision) : nil
        document.jumpLine = nil
        document.jumpHeadingID = nil
        document.jumpFraction = nil
        switch newMode {
        case .read:
            previewSurfaceFocusToken = UUID()
            document.editorJumpAnchor = nil
            document.previewJumpAnchor = anchor
        case .write:
            editorSurfaceFocusToken = UUID()
            document.previewJumpAnchor = nil
            // A formatting request from Read reveals the retained source
            // selection instead of scrolling back to the preview's viewport.
            document.editorJumpAnchor = document.editorSession.revealSelectionOnNextHost ? nil : anchor
        case .split:
            previewSurfaceFocusToken = UUID()
            // Land both freshly mounted panes on the same content so Side by
            // Side opens aligned to where the user was.
            document.editorJumpAnchor = anchor
            document.previewJumpAnchor = anchor
        }
        // A mode change starts a clean sync slate.
        splitSyncSource = nil
        scrollSyncSession = UUID()
        if document.editorSession.find.usesRegex { dismissEditorFind() }
        mode = newMode
        if newMode == .split {
            realignPreviewToEditorAfterEntry()
        }
    }

    /// A preview gutter number was clicked: select its source line in the
    /// editor. Side by Side selects it in place and moves focus to the editor,
    /// leaving the preview where the user clicked. Read mode opens the editor
    /// with the line at the top, as an outline jump places a heading, then
    /// selects it.
    private func revealSourceLineInEditor(_ line: Int, inSplit: Bool) {
        if inSplit {
            focusedPane = .editor
        } else {
            guard mode == .read else { return }
            Task { await document.flushPendingRender() }
            deliver(anchor: ViewportAnchor(
                sourceLine: line,
                scrollFraction: fraction(forLine: line, totalLines: totalLineCount),
                fallbackHeadingID: document.rendered.outline.heading(atOrAbove: line)?.id
            ), to: .write)
        }
        document.editorLineSelection = LineSelectionRequest(line: line)
    }

    private func editPreviewParagraph(_ hit: PreviewParagraphHit, resourceToken: UUID) {
        guard mode != .write, let editor = document.placePreviewCaret(hit, for: resourceToken) else { return }
        document.editorLineSelection = nil
        document.showsFormattingTargetNotice = false
        if mode == .read {
            document.editorSession.revealSelectionOnNextHost = true
            deliver(anchor: ViewportAnchor(sourceLine: hit.line), to: .write)
        } else {
            // Side by Side already hosts the document's editor.
            focusedPane = .editor
            focusedFindPane = nil
            editor.window?.makeFirstResponder(editor)
            editor.scrollRangeToVisible(editor.selectedRange())
        }
    }

    private var previewFormulaEditing: MarkdownPreviewView.FormulaEditing {
        let revision = document.renderedTextMutationRevision
        return MarkdownPreviewView.FormulaEditing(
            revision: revision, editableLines: document.renderedEditableFormulaLines,
            editLabel: settings.text(.formulaEditButton), revealLabel: settings.text(.formulaRevealButton),
            focusLine: formulaFocus?.revision == revision ? formulaFocus?.line : nil)
    }

    private func editPreviewFormula(line: Int, revision: Int, window: NSWindow) {
        guard mode == .read else { return }
        guard let target = document.previewFormulaTarget(line: line, renderedAt: revision) else {
            reportFormulaChanged()
            return
        }
        guard let edit = target.edit else {
            offerFormulaSource(target, in: window)
            return
        }
        formulaSheet.edit(edit.source, in: window, settings: settings) { replacement, beforeMutation in
            await document.applyPreviewFormula(target, replacement: replacement, beforeMutation: beforeMutation) {
                mode == .read && !isCapturingPreviewAnchor
            }
        } onDismiss: { outcome in
            guard mode == .read else { return }
            switch outcome {
            case .applied:
                formulaFocus = (revision &+ 1, line)
                document.previewJumpAnchor = previewAnchor
                document.renderImmediately()
            case .openSource:
                revealFormulaSource(target)
            case .stale:
                reportFormulaChanged()
            }
        }
    }

    private func offerFormulaSource(_ target: DocumentStore.PreviewFormulaTarget, in window: NSWindow) {
        formulaSheet.offerSource(in: window, settings: settings) {
            revealFormulaSource(target)
        }
    }

    private func revealFormulaSource(_ target: DocumentStore.PreviewFormulaTarget) {
        guard mode == .read else { return }
        guard document.isCurrent(target) else { reportFormulaChanged(); return }
        revealSourceLineInEditor(target.line, inSplit: false)
    }

    private func reportFormulaChanged() {
        document.alert = DocumentAlert(message: settings.text(.formulaEditUnavailable),
                                       detail: settings.text(.formulaEditUnavailableDetail))
    }

    /// Entering Side by Side rebuilds the preview web view; its reload can land
    /// the page at the top before the handed-off `previewJumpAnchor` settles
    /// (notably Preview→Split, where the binding is consumed by the outgoing web
    /// view and never reaches the rebuilt one). Once both panes are up, re-drive
    /// the preview from the editor — the reliable source of truth, already landed
    /// on the target line — through `previewJumpAnchor` so it re-pins via the
    /// mode-switch settle loop and survives async math/diagram reflow. Retried so
    /// the realignment lands whether the preview finishes loading early or late.
    private func realignPreviewToEditorAfterEntry() {
        let session = scrollSyncSession
        for delay in [0.5, 1.2] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard mode == .split, !isScrollSyncPaused, scrollSyncSession == session,
                      splitSyncSource == nil else { return }
                document.previewJumpAnchor = editorAnchorForPreview()
            }
        }
    }

    /// The editor's live viewport anchor (falling back to the last reported
    /// line), completed with the heading/fraction fallbacks the preview needs
    /// when block metadata cannot resolve.
    private func editorAnchorForPreview() -> ViewportAnchor {
        var anchor = editorViewport.currentAnchor() ?? ViewportAnchor(
            sourceLine: editorAnchorLine,
            scrollFraction: fraction(forLine: editorAnchorLine, totalLines: totalLineCount)
        )
        if let line = anchor.sourceLine {
            anchor.fallbackHeadingID = document.rendered.outline.heading(atOrAbove: line)?.id
        }
        return anchor
    }

    /// The preview anchor to apply to the editor: the fresh capture when it
    /// answered, else the cached debounced anchor. A heading-only anchor is
    /// resolved to its source line here, where the outline is known.
    private func previewAnchorForEditor(fresh: ViewportAnchor?) -> ViewportAnchor {
        var anchor = fresh ?? previewAnchor ?? ViewportAnchor()
        if anchor.sourceLine == nil,
           let headingID = anchor.fallbackHeadingID,
           let heading = document.rendered.outline.heading(forID: headingID) {
            anchor.sourceLine = heading.line
            anchor.sourceEndLine = nil
            anchor.intraBlockProgress = 0
        }
        return anchor
    }

    private var totalLineCount: Int {
        document.text.reduce(into: 1) { count, character in
            if character == "\n" { count += 1 }
        }
    }

    private enum SelectedContent: Hashable, Sendable {
        case markdown([String])
        case renderedHTML(String)
    }

    private var usesEditorSelection: Bool {
        mode == .write || (mode == .split && focusedPane == .editor)
    }

    private var selectedContent: SelectedContent? {
        if usesEditorSelection {
            guard let fragments = editorSelection?.fragments, !fragments.isEmpty else { return nil }
            return .markdown(fragments)
        }
        return previewSelection.map(SelectedContent.renderedHTML)
    }

    @ViewBuilder
    private var editorSurface: some View {
        switch mode {
        case .write:
            editorPane(inSplit: false)
        case .read:
            previewPane(inSplit: false)
        case .split:
            // Editor on the left, live preview on the right, with a draggable
            // divider (HSplitView). Each pane is clamped to a usable minimum.
            HSplitView {
                editorPane(inSplit: true)
                    .frame(minWidth: DocumentLayoutMetrics.splitEditorMinWidth)
                previewPane(inSplit: true)
                    .frame(minWidth: DocumentLayoutMetrics.splitPreviewMinWidth)
            }
        }
    }

    /// The editor surface (with its find bar). In Side by Side it also drives
    /// the preview on scroll and claims focus on interaction; the mode-toggle
    /// shortcut (Esc) is disabled so it cannot accidentally leave split.
    @ViewBuilder
    private func editorPane(inSplit: Bool) -> some View {
        VStack(spacing: 0) {
            if let rejection = document.tableEditingRejection {
                Text(settings.text(rejection.localizationKey))
                    .font(.callout)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.regularMaterial)
                    .accessibilityIdentifier("tableEditingNotice")
                    .allowsHitTesting(false)
            }
            if let title = document.formatRejection ?? document.pasteNotice?.title {
                HStack {
                    Text(settings.text(title)).font(.callout)
                    Spacer()
                    Button {
                        if document.formatRejection != nil { document.formatRejection = nil }
                        else { document.pasteNotice = nil }
                    } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain)
                        .accessibilityLabel(settings.text(.close))
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.regularMaterial)
                .accessibilityIdentifier(document.formatRejection == nil ? "pasteNotice" : "formatEditingNotice")
            }
            if document.showsFormattingTargetNotice {
                Text(settings.text(.formattingTargetNotice))
                    .font(.callout)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.regularMaterial)
                    .accessibilityIdentifier("formattingTargetNotice")
                    .allowsHitTesting(false)
            }

            if editorFindVisible {
                NativeFindBar(pane: .editor) {
                    EditorFindBar(
                        query: findQueryBinding(for: .editor),
                        replacement: editorReplacementBinding,
                        showsReplace: editorFindShowsReplace,
                        focusToken: editorFindFocusToken,
                        statusText: editorStatusText,
                        settings: settings,
                        onSubmitQuery: { editorFindNavigation = FindCommand(.search) },
                        onNext: { handleEditorFindAction(.next) },
                        onPrevious: { handleEditorFindAction(.previous) },
                        onReplace: { requestEditorReplacement(.current) },
                        onReplaceAll: { requestEditorReplacement(.all) },
                        onClose: { dismissEditorFind(refocusEditor: true) },
                        onFocusChange: { editing in updateFindFieldFocus(.editor, editing: editing) },
                        findSession: document.editorSession.find, matchCount: editorMatchTotal,
                        onUseSelection: { document.editorSession.find.useSelection(in: document.editorSession.textView) }
                    )
                }
                .transition(findDialogTransition)
                .zIndex(1)
            }

            MarkdownEditorView(
                text: $document.text,
                jumpLine: $document.jumpLine,
                jumpFraction: $document.jumpFraction,
                jumpAnchor: $document.editorJumpAnchor,
                viewportReader: editorViewport,
                onAnchorLineChange: { line, drivesPreviewSync in
                    editorAnchorLine = line
                    if !inSplit || splitSyncSource != .preview {
                        outlineSourceLine = line
                        if drivesPreviewSync { clickedOutlineHeadingID = nil }
                    }
                    // A genuine user scroll or the mode-switch settle aligns the
                    // preview; an edit-induced caret-reveal scroll must not (the
                    // edit-follow keeps the caret visible instead).
                    if inSplit, drivesPreviewSync { syncEditorToPreview(line: line) }
                },
                onTextEdit: { caretLine in
                    document.showsFormattingTargetNotice = false
                    document.tableEditingRejection = nil
                    document.formatRejection = nil
                    clickedOutlineHeadingID = nil
                    if inSplit { markEditorEditInSplit(caretLine: caretLine) }
                },
                onEscape: handleEditorEscape,
                findQuery: $editorFindQuery,
                findOptions: document.editorSession.find.options,
                findScope: document.editorSession.find.scope,
                findUsesRegex: document.editorSession.find.usesRegex,
                findRegexResultsEpoch: document.editorSession.find.regexResultsEpoch,
                validatesRegexReplacement: editorFindVisible && editorFindShowsReplace,
                showsFindHighlights: showsEditorFindHighlights,
                findMayRevealMatches: editorFindVisible && !document.showsFormattingTargetNotice
                    && (!document.editorSession.find.usesRegex || !inSplit || focusedPane == .editor),
                findNavigation: $editorFindNavigation,
                findReplacement: $editorFindReplacement,
                replaceCommand: $editorReplaceCommand,
                focusToken: editorSurfaceFocusToken
                    ?? (contentState.folderSidebar == nil ? initialSurfaceFocusToken : nil),
                lineSelection: $document.editorLineSelection,
                focusOnProgrammaticScroll: !inSplit,
                onFindShortcut: { action in
                    if inSplit { focusedPane = .editor }
                    handleEditorFindAction(action)
                },
                onFindResult: { total, index in
                    editorMatchTotal = total
                    editorMatchIndex = index
                },
                onInsertImageAttachments: { sources, range, source in
                    _ = await document.insertImageAttachments(sources, folder: settings.attachmentFolder,
                        handling: settings.imageFileHandling, insertionRange: range, expectedText: source)
                },
                showsLineNumbers: settings.showsLineNumbersInEditor,
                usesTypewriterScrolling: settings.usesTypewriterScrolling,
                // Keep all search results legible while the source Find bar is open.
                usesFocusMode: settings.usesFocusMode && !editorFindVisible,
                session: document.editorSession,
                formatCommand: document.formatCommand,
                sourceAccessibilityLabel: settings.text(.markdownSource),
                typography: settings.typography,
                onSelectionChange: { selection in
                    editorSelection = selection
                    if inSplit, let view = document.editorSession.textView,
                       view.window?.firstResponder === view { focusedPane = .editor }
                }
            )
        }
    }

    /// The preview surface (with its find bar). In Side by Side it re-renders in
    /// place as the document changes (`liveUpdate`), drives the editor on scroll,
    /// and keeps both panes mounted when editing a clicked paragraph.
    @ViewBuilder
    private func previewPane(inSplit: Bool) -> some View {
        let resourceToken = document.remoteResourceContextToken
        let snapshot = OutlinePreviewSnapshot(
            resourceToken: resourceToken,
            sourceRevision: document.renderedSourceLineRevision,
            typography: settings.typography
        )
        VStack(spacing: 0) {
            if previewFindVisible {
                NativeFindBar(pane: .preview) {
                    PreviewFindBar(
                        query: findQueryBinding(for: .preview),
                        focusToken: previewFindFocusToken,
                        statusText: previewStatusText,
                        settings: settings,
                        onSubmitQuery: { previewFindNavigation = FindCommand(.search) },
                        onNext: { handlePreviewFindAction(.next) },
                        onPrevious: { handlePreviewFindAction(.previous) },
                        onClose: { dismissPreviewFind(refocusPreview: true) },
                        onFocusChange: { editing in updateFindFieldFocus(.preview, editing: editing) },
                        findSession: document.editorSession.find
                    )
                }
            }

            if suspendsFolderPreview {
                // Hidden folder tabs keep their permission for explicit output
                // but only the selected tab starts a network-capable preview.
                Color.clear
            } else if document.hasCurrentResourcePreview {
                MarkdownPreviewView(
                    html: document.rendered.html,
                    bodyHTML: document.rendered.body,
                    mathMacros: document.rendered.mathMacros,
                    baseURL: document.baseURL,
                    remoteResourcePolicy: document.remoteResourcePolicy,
                    remoteResourceContextToken: resourceToken,
                    onRegisterResourceInvalidator: { invalidate in
                        document.registerRemoteResourceInvalidator(for: resourceToken, invalidate)
                    },
                    onRemoteImageDetected: { revision in
                        document.notePreviewRemoteImage(for: resourceToken, renderedAt: revision)
                    },
                    liveUpdate: inSplit,
                    holdsReadingPosition: inSplit && isScrollSyncPaused,
                    showsFrontMatter: showsFrontMatterInPreview,
                    showsLineNumbers: settings.showsLineNumbersInPreview,
                    sourceLineRevision: document.renderedSourceLineRevision,
                    textRevision: document.renderedTextMutationRevision,
                    editParagraphTitle: settings.text(.editParagraphInSource),
                    onEditParagraph: { editPreviewParagraph($0, resourceToken: resourceToken) },
                    formulaEditing: inSplit ? nil : previewFormulaEditing,
                    onEditFormula: { line, revision, window in
                        editPreviewFormula(line: line, revision: revision, window: window)
                    },
                    tableColumnWidths: document.previewTableColumnWidths,
                    jumpHeadingID: $document.jumpHeadingID,
                    animatesHeadingJump: document.animatesPreviewHeadingJump,
                    jumpFraction: $document.jumpFraction,
                    jumpAnchor: $document.previewJumpAnchor,
                    viewportReader: previewViewport,
                    onAnchorChange: { anchor, isUserInitiated in
                        previewAnchor = anchor
                        if !inSplit || splitSyncSource != .editor {
                            outlineSourceLine = anchor.targetSourceLine
                                ?? document.rendered.outline.heading(forID: anchor.fallbackHeadingID ?? "")?.line ?? 1
                            if isUserInitiated { clickedOutlineHeadingID = nil }
                        }
                        if !inSplit, mode == .read, isUserInitiated { sourceBeforeRead = nil }
                        if inSplit, isUserInitiated { syncPreviewToEditor(anchor: anchor) }
                    },
                    onPausedInteraction: { if inSplit && isScrollSyncPaused { focusedPane = .preview } },
                    onEnterEdit: { if !inSplit { requestMode(.write) } },
                    onEscape: { handlePreviewEscape() },
                    onToggleTask: { line, checked, revision, restoreBoxes in
                        if inSplit { focusedPane = .preview }
                        // Capture the live viewport first so the re-render the
                        // toggle triggers can land back where the user was.
                        previewViewport.currentAnchor { fresh in
                            guard document.toggleTask(atLine: line, to: checked, renderedAt: revision) else {
                                restoreBoxes()
                                return
                            }
                            document.previewJumpAnchor = fresh ?? previewAnchor
                        }
                    },
                    onRevealSourceLine: { line in revealSourceLineInEditor(line, inSplit: inSplit) },
                    onOpenMarkdownLink: onOpenMarkdownLink,
                    onMissingLocalLink: { document.reportMissingLocalLink($0) },
                    findQuery: $previewFindQuery,
                    findMayRevealMatches: previewFindVisible,
                    findOptions: document.editorSession.find.options,
                    findNavigation: $previewFindNavigation,
                    focusToken: previewSurfaceFocusToken
                        ?? (contentState.folderSidebar == nil ? initialSurfaceFocusToken : nil),
                    focusState: previewFocusState,
                    onFindShortcut: { action in
                        if inSplit { focusedPane = .preview }
                        handlePreviewFindAction(action)
                    },
                    onFindResult: { total, index in
                        previewMatchTotal = total
                        previewMatchIndex = index
                    },
                    onFindUnavailable: { document.editorSession.find.previewUnavailable = $0 },
                    localImageMissingLabel: settings.text(.imageNotFound),
                    remoteImageUnavailableLabel: settings.text(.remoteImageUnavailable),
                    remoteImageBlockedLabel: settings.text(.remoteImageBlocked),
                    genericImageLoadFailedLabel: settings.text(.imageLoadFailed),
                    mermaidViewerLanguage: settings.effectiveLanguage,
                    typography: settings.typography,
                    onOutlineMarginChange: canShowFloatingOutline ? { width in
                        guard previewOutlineMargin?.snapshot != snapshot || previewOutlineMargin?.width != width else { return }
                        previewOutlineMargin = (snapshot, width)
                    } : nil,
                    onSelectionChange: { selection in
                        previewSelection = selection
                        if inSplit, selection != nil,
                           SplitPane.containing(document.editorSession.textView?.window?.firstResponder) == .preview {
                            focusedPane = .preview
                        }
                    }
                )
                .id(resourceToken)
                .overlay(alignment: .topTrailing) {
                    if canShowFloatingOutline {
                        floatingOutline(for: snapshot)
                    }
                }
            } else {
                ProgressView(settings.text(.remoteImagesPreparing))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private struct OutlinePreviewSnapshot: Equatable {
        let resourceToken: UUID
        let sourceRevision: Int
        let typography: TypographySettings
    }

    private func floatingOutline(for snapshot: OutlinePreviewSnapshot) -> some View {
        GeometryReader { geometry in
            if FloatingOutlineLayout.isVisible(
                mode: mode,
                hasHeadings: !document.rendered.outline.isEmpty,
                showsLeftOutline: showsLeftOutline,
                previewWidth: geometry.size.width,
                typography: snapshot.typography,
                measuredMargin: previewOutlineMargin?.snapshot == snapshot ? previewOutlineMargin?.width : nil
            ) {
                FloatingOutline(
                    headings: document.rendered.outline,
                    selectedHeadingID: selectedOutlineHeadingID,
                    settings: settings,
                    viewportHeight: geometry.size.height,
                    onSelect: { selectOutlineHeading($0, animated: true) }
                )
                .padding(.top, 24)
                .padding(.trailing, FloatingOutlineLayout.trailingInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
    }

    // MARK: Side by Side scroll synchronization

    private func toggleScrollSynchronization() {
        guard mode == .split else { return }
        isScrollSyncPaused.toggle()
        let session = UUID()
        scrollSyncSession = session
        splitSyncToken = UUID()
        splitSyncSource = nil
        suppressPreviewDrivenEditorSyncUntil = .distantPast
        previewViewport.setScrollSyncPaused(isScrollSyncPaused, activePane: focusedPane)
        guard !isScrollSyncPaused else { return }

        switch focusedPane {
        case .editor:
            syncEditorToPreview(line: editorAnchorLine, whenReady: true)
        case .preview:
            // A recent wheel event may not have delivered its debounced anchor.
            // A newer gesture or toggle supersedes this one-time alignment.
            let token = splitSyncToken
            previewViewport.currentAnchor(whenReady: true) { fresh in
                guard scrollSyncSession == session, splitSyncToken == token,
                      focusedPane == .preview, let anchor = fresh ?? previewAnchor else { return }
                syncPreviewToEditor(anchor: anchor)
            }
        }
    }

    /// Editor scrolled: drive the preview to the matching source position with a
    /// lightweight, continuous follow (no mode-switch pinning), so the preview
    /// tracks the drag smoothly instead of snapping between block tops. Ignored
    /// while the editor is itself following the preview, so the two cannot
    /// oscillate. The editor reports a fractional top line so sub-line scrolling
    /// is reflected continuously.
    private func syncEditorToPreview(line: Int, whenReady: Bool = false) {
        guard mode == .split, splitSyncSource != .preview else { return }
        focusedPane = .editor
        guard !isScrollSyncPaused else { return }
        markSyncSource(.editor)
        let fractionalLine = editorViewport.currentTopFractionalLine() ?? Double(line)
        previewViewport.scrollToFollowLine(fractionalLine, whenReady: whenReady)
    }

    /// Preview scrolled: drive the editor to the matching source position with a
    /// lightweight, continuous follow. Ignored while the preview is itself
    /// following the editor.
    private func syncPreviewToEditor(anchor: ViewportAnchor) {
        guard mode == .split,
              splitSyncSource != .editor,
              SplitEditSyncGate.allowsPreviewDrivenEditorSync(
                now: Date(),
                suppressUntil: suppressPreviewDrivenEditorSyncUntil
              ) else { return }
        // In a paused window the WebKit gesture reports ownership immediately.
        // A delayed anchor may arrive after the writer has returned to the editor.
        guard !isScrollSyncPaused else { return }
        focusedPane = .preview
        markSyncSource(.preview)
        editorViewport.scrollToFollowLine(fractionalSourceLine(from: anchor))
    }

    /// Text edits are the editor's strongest ownership signal. While the render
    /// pipeline catches up, preview anchor reports are layout fallout, not user
    /// intent, so keep the editor as the sync driver for a short grace window.
    /// The preview is told to keep the caret's source line in view: each coalesced
    /// live re-render applies the follow right after it swaps the content (so the
    /// DOM is current and no `keepPinned` loop competes), and only moves the
    /// preview when that line is off-screen. Edit-induced editor scrolls do not
    /// drive the preview (only genuine user scrolls do — see `onAnchorLineChange`),
    /// and the editor pane is never driven, so this cannot bounce the editor.
    private func markEditorEditInSplit(caretLine: Int) {
        guard mode == .split else { return }
        focusedPane = .editor
        guard !isScrollSyncPaused else { return }
        suppressPreviewDrivenEditorSyncUntil = SplitEditSyncGate.suppressionDeadline(afterEditAt: Date())
        markSyncSource(.editor, cooldown: SplitEditSyncGate.editSuppressionWindow)
        previewViewport.setPendingEditFollow(caretLine)
    }

    /// Converts a preview viewport anchor into a fractional source line for the
    /// editor to follow: the block's start line advanced by intra-block progress
    /// across its span, with heading and proportional fallbacks resolved here
    /// where the outline is known.
    private func fractionalSourceLine(from anchor: ViewportAnchor) -> Double {
        if let line = anchor.sourceLine {
            let end = anchor.sourceEndLine ?? line
            let span = Double(max(0, end - line))
            return Double(line) + clampedUnitProgress(anchor.intraBlockProgress) * span
        }
        if let headingID = anchor.fallbackHeadingID,
           let heading = document.rendered.outline.heading(forID: headingID) {
            return Double(heading.line)
        }
        return clampedUnitProgress(anchor.scrollFraction) * Double(max(1, totalLineCount))
    }

    /// Marks `pane` as the current sync driver and arms a short cooldown. The
    /// follower's programmatic scroll suppresses its own anchor reporting, and
    /// this guard ignores the single settle-time report that still arrives, so a
    /// drive in one direction cannot bounce back as a drive in the other.
    private func markSyncSource(_ pane: SplitPane, cooldown: TimeInterval = 0.25) {
        splitSyncSource = pane
        let token = UUID()
        splitSyncToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + cooldown) {
            if splitSyncToken == token {
                splitSyncSource = nil
            }
        }
    }
}

/// The two surfaces of Side by Side mode.
enum SplitPane {
    case editor
    case preview

    @MainActor static func containing(_ responder: NSResponder?) -> Self? {
        var view = responder as? NSView
        while let current = view {
            if current is MarkdownSourceTextView { return .editor }
            if let web = current as? WKWebView, web.navigationDelegate is MarkdownPreviewView.Coordinator { return .preview }
            view = current.superview
        }
        return nil
    }
}

private struct OutlineSidebar: View {
    let headings: [Heading]
    let selectedHeadingID: String?
    let settings: AppSettings
    let width: CGFloat
    let showsTitle: Bool
    let onSelect: (Heading) -> Void
    @State private var keyboardSelectedHeadingID: String?
    @State private var selectionSync = OutlineSelectionSyncState()

    private var activeHeadingID: String? {
        keyboardSelectedHeadingID ?? selectedHeadingID
    }

    /// Selection drives navigation: changing the selected row (mouse, keyboard,
    /// or VoiceOver) scrolls to the heading. Programmatic selection updates from
    /// the document viewport go through `onChange(of: selectedHeadingID)` instead
    /// of this setter, so following the scroll position never re-triggers a jump.
    private var selectionBinding: Binding<String?> {
        Binding(
            get: { activeHeadingID },
            set: { newID in
                keyboardSelectedHeadingID = newID
                if selectionSync.isApplying { return }
                guard let newID,
                      let heading = headings.first(where: { $0.id == newID }) else {
                    return
                }
                // The List writes its selection during a SwiftUI view update.
                // Defer the document jump so its published bindings are changed
                // after that update has completed.
                DispatchQueue.main.async { onSelect(heading) }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsTitle {
                Text(settings.text(.outline))
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.top, 14)
                    .padding(.bottom, 8)
            }

            if headings.isEmpty {
                Text(settings.text(.noHeadings))
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                    .padding(14)
                    .accessibilityLabel(settings.text(.noHeadings))
                Spacer()
            } else {
                // A plain (non-Button) List row is the only structure that
                // reliably surfaces the heading title as the row's native
                // accessibility label and its selection as AXSelected; wrapping
                // the row in a Button or attaching an accessibility action makes
                // AppKit drop the label. Navigation is therefore driven by the
                // selection binding, so a mouse click, VoiceOver activation, and
                // Return all scroll to the heading without coordinate clicking.
                List(selection: selectionBinding) {
                    ForEach(headings) { heading in
                        HStack(spacing: 0) {
                            Color.clear
                                .frame(width: CGFloat(max(0, heading.level - 1)) * 12)
                            Text(heading.title)
                                .lineLimit(1)
                                .font(heading.level == 1 ? .callout.weight(.semibold) : .callout)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .foregroundStyle(activeHeadingID == heading.id ? .primary : .secondary)
                        .contentShape(Rectangle())
                        .tag(heading.id)
                        .accessibilityHint(settings.text(.navigateToHeading))
                    }
                }
                .listStyle(.sidebar)
                .focusable()
                .background(OutlineNativeSelectionFollower(
                    headingIDs: headings.map(\.id),
                    selectedHeadingID: selectedHeadingID,
                    selectionSync: selectionSync
                ))
                // Arrow keys move the selection without jumping; Return activates.
                .onMoveCommand(perform: moveSelection)
                .onSubmit(activateSelectedHeading)
            }
        }
        .frame(width: width)
        .background(.regularMaterial)
        .onChange(of: selectedHeadingID) { _, newValue in
            keyboardSelectedHeadingID = newValue
        }
    }

    private func activate(_ heading: Heading) {
        keyboardSelectedHeadingID = heading.id
        onSelect(heading)
    }

    private func activateSelectedHeading() {
        guard let id = activeHeadingID,
              let heading = headings.first(where: { $0.id == id }) else {
            return
        }
        activate(heading)
    }

    private func moveSelection(_ direction: MoveCommandDirection) {
        guard !headings.isEmpty else { return }
        let move: OutlineMoveDirection
        switch direction {
        case .up:
            move = .up
        case .down:
            move = .down
        default:
            return
        }
        keyboardSelectedHeadingID = OutlineKeyboardNavigation.selectedID(
            after: move,
            in: headings,
            currentID: activeHeadingID
        )
    }
}

/// SwiftUI List does not reliably reveal or select a newly active row when it
/// was outside the realized rows. The native table can do both without
/// rebuilding the List or moving keyboard focus away from the preview.
@MainActor
private final class OutlineSelectionSyncState {
    var isApplying = false
}

private final class OutlineFollowerAnchorView: NSView {
    var onAttach: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in self?.onAttach?() }
    }
}

private struct OutlineNativeSelectionFollower: NSViewRepresentable {
    let headingIDs: [String]
    let selectedHeadingID: String?
    let selectionSync: OutlineSelectionSyncState

    func makeNSView(context: Context) -> OutlineFollowerAnchorView {
        OutlineFollowerAnchorView(frame: .zero)
    }

    func updateNSView(_ view: OutlineFollowerAnchorView, context: Context) {
        let coordinator = context.coordinator
        coordinator.headingIDs = headingIDs
        coordinator.selectedHeadingID = selectedHeadingID
        coordinator.selectionSync = selectionSync
        view.onAttach = { [weak view, weak coordinator] in
            guard let view, let coordinator else { return }
            coordinator.applySelection(in: view)
        }
        DispatchQueue.main.async { [weak view, weak coordinator] in
            guard let view, let coordinator else { return }
            coordinator.applySelection(in: view)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor final class Coordinator {
        var headingIDs: [String] = []
        var selectedHeadingID: String?
        var selectionSync: OutlineSelectionSyncState?
        private weak var lastTable: NSTableView?
        private var lastHeadingID: String?
        private var lastRow: Int?

        func applySelection(in view: NSView) {
            guard let selectedHeadingID else {
                lastTable = nil
                lastHeadingID = nil
                lastRow = nil
                return
            }
            guard let row = headingIDs.firstIndex(of: selectedHeadingID) else { return }
            if lastHeadingID == selectedHeadingID,
               lastRow == row,
               lastTable?.window === view.window { return }
            guard let root = view.window?.contentView,
                  let table = Self.findTable(in: root, rowCount: headingIDs.count) else { return }

            let rowRect = table.rect(ofRow: row)
            if !table.visibleRect.contains(rowRect) {
                table.scrollRowToVisible(row)
            }
            if table.selectedRow != row {
                selectionSync?.isApplying = true
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                selectionSync?.isApplying = false
            }
            lastTable = table
            lastHeadingID = selectedHeadingID
            lastRow = row
        }

        private static func findTable(in view: NSView, rowCount: Int) -> NSTableView? {
            if let table = view as? NSTableView, table.numberOfRows == rowCount { return table }
            for child in view.subviews {
                if let table = findTable(in: child, rowCount: rowCount) { return table }
            }
            return nil
        }
    }
}
