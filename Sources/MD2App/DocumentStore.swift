import AppKit
import Darwin
import Foundation
import MD2Core
import UniformTypeIdentifiers

enum RemoteImageOverride: Equatable {
    case inherit
    case allow
    case block
}

@MainActor
protocol DocumentRecoveryWriting {
    func write(_ snapshot: DocumentRecoverySnapshot) throws
    func remove(_ id: UUID) throws
}

extension DocumentRecoveryRepository: DocumentRecoveryWriting {}

@MainActor
final class DocumentStore: ObservableObject {
    @Published var text: String {
        didSet {
            // Source bytes matter for saving and UTF-16 editor offsets. Swift
            // String equality treats different Unicode normalizations as equal.
            // Most typing changes the byte count. Otherwise NSString compares
            // literal code units efficiently, as the editor session does.
            guard text.utf8.count != oldValue.utf8.count || !(text as NSString).isEqual(to: oldValue) else { return }
            stopConversion(sourceChanged: true)
            textMutationRevision &+= 1
            sourceLineRevision &+= 1
            if encodingConversionRequest != nil { encodingConversionRequest = nil }
            // The expensive full-document render that feeds the preview/stats is
            // coalesced off the keystroke path (see `scheduleRender`) so sustained
            // typing is never blocked by a whole-document re-render on every
            // character. Loads schedule their own render after updating the file URL.
            guard !isLoading else { return }
            isDirty = true
            scheduleRender()
            scheduleAutosaveIfNeeded()
            scheduleRecovery()
        }
    }

    @Published private(set) var rendered: RenderedDocument
    /// Effective policy, separate from the document's own choice and the
    /// folder's optional grant. The document choice and file veto are ephemeral.
    @Published private(set) var remoteResourcePolicy: RemoteResourcePolicy = .blocked
    @Published private(set) var remoteImageOverride: RemoteImageOverride = .inherit
    private var folderAllowsRemoteImages = false
    private var remoteImageFileReference: DocumentCopyFileReference?
    var onRemoteImageBackingChanged: (() -> Void)?
    var onRemoteImageOverrideChanged: ((RemoteImageOverride) -> Void)?

    var remoteImageBacking: (url: URL, reference: DocumentCopyFileReference)? {
        guard !isClosed, !backingFileMissing, let fileURL, let remoteImageFileReference else { return nil }
        return (fileURL, remoteImageFileReference)
    }
    @Published private(set) var remoteResourceContextToken = UUID()
    @Published private(set) var renderedRemoteResourceContextToken: UUID?
    private var remoteResourceInvalidator: (@MainActor () -> Void)?
    private var remoteResourceReport = RemoteResourceReport(origins: [], isPartial: false)
    @Published private var previewDetectedRemoteImage = false

    var hasRemoteImageEvidence: Bool {
        remoteResourceReport.hasRemoteImages || previewDetectedRemoteImage
    }

    var hasCurrentResourcePreview: Bool {
        renderedRemoteResourceContextToken == remoteResourceContextToken
    }

    var canInspectRemoteResources: Bool {
        !isClosed && hasCurrentResourcePreview && !hasPendingRender
    }

    func inspectRemoteResources() async -> RemoteResourceReport? {
        guard !Task.isCancelled, canInspectRemoteResources else { return nil }
        if previewDetectedRemoteImage, !remoteResourceReport.hasRemoteImages {
            return RemoteResourceReport(origins: remoteResourceReport.origins, isPartial: true)
        }
        return remoteResourceReport
    }

    /// Preview observations are advisory. An old render or WebKit host cannot
    /// affect the current document's controls.
    func notePreviewRemoteImage(for token: UUID, renderedAt revision: Int) {
        guard resourceContextIsCurrent(token), hasCurrentResourcePreview,
              revision == renderedSourceLineRevision, revision == sourceLineRevision,
              !previewDetectedRemoteImage else { return }
        previewDetectedRemoteImage = true
    }

    /// Called by a native control only. This deliberately bypasses the source
    /// text pipeline: permission changes create no dirty, save, or Undo action.
    func setRemoteImagesAllowed(_ allowed: Bool) {
        setRemoteImageOverride(allowed ? .allow : .inherit)
    }

    func setRemoteImageOverride(_ choice: RemoteImageOverride) {
        guard !isClosed else { return }
        if remoteImageOverride != choice { remoteImageOverride = choice }
        onRemoteImageOverrideChanged?(choice)
        updateRemoteImagePolicy()
    }

    func setFolderRemoteImages(allowed: Bool, blockedForFile: Bool) {
        guard !isClosed else { return }
        folderAllowsRemoteImages = allowed
        if blockedForFile, remoteImageOverride == .inherit { remoteImageOverride = .block }
        else if !blockedForFile, remoteImageOverride == .block { remoteImageOverride = .inherit }
        updateRemoteImagePolicy()
    }

    private func updateRemoteImagePolicy() {
        let allowsImages = remoteImageOverride == .allow || (remoteImageOverride == .inherit && folderAllowsRemoteImages)
        let policy: RemoteResourcePolicy = allowsImages ? .allowRemoteImages : .blocked
        guard policy != remoteResourcePolicy else { return }
        replaceRemoteResourceContext(policy: policy, keepingImageEvidence: true)
        renderImmediately()
    }

    private func refreshInheritedRemoteImages() {
        if folderAllowsRemoteImages && remoteImageOverride == .inherit { onRemoteImageBackingChanged?() }
    }

    private func resetRemoteImageChoices() {
        if remoteImageOverride != .inherit { remoteImageOverride = .inherit }
        folderAllowsRemoteImages = false
    }

    /// SwiftUI teardown runs later; cancel the active WebKit context synchronously
    /// before a policy or document replacement can return to the event loop.
    func registerRemoteResourceInvalidator(for token: UUID, _ invalidate: @escaping @MainActor () -> Void) {
        guard !isClosed, token == remoteResourceContextToken else { invalidate(); return }
        remoteResourceInvalidator = invalidate
    }

    private func replaceRemoteResourceContext(
        policy: RemoteResourcePolicy = .blocked,
        keepingConversionNotice: Bool = false,
        keepingImageEvidence: Bool = false
    ) {
        remoteResourceInvalidator?()
        remoteResourceInvalidator = nil
        // Advance identity before cancellation callbacks: they may complete
        // synchronously and must not publish an obsolete error or clear a new job.
        remoteResourceContextToken = UUID()
        remoteResourcePolicy = policy
        renderedRemoteResourceContextToken = nil
        if !keepingImageEvidence {
            remoteResourceReport = RemoteResourceReport(origins: [], isPartial: false)
            previewDetectedRemoteImage = false
        }
        renderGeneration &+= 1
        pdfExporter?.cancel()
        documentPrinter?.cancel()
        if keepingConversionNotice {
            stopConversion(sourceChanged: true)
        } else {
            cancelConversion()
        }
        pdfExporter = nil
        documentPrinter = nil
        preparingDerivedArtifact = nil
    }

    private func resourceContextIsCurrent(_ token: UUID) -> Bool {
        !Task.isCancelled && !isClosed && remoteResourceContextToken == token
    }
    let copyFlow = DocumentCopyFlow()
    @Published private(set) var fileURL: URL? {
        didSet {
            if oldValue != fileURL {
                invalidateEncodingBinding()
                stopConversion(sourceChanged: true)
                editorSession.invalidatePasteContext()
            }
        }
    }
    @Published private(set) var isDirty = false
    @Published private(set) var fileFormat = MarkdownFileFormat()
    private var diskFileFormat: MarkdownFileFormat?
    @Published private(set) var backingFileMissing = false {
        didSet {
            if backingFileMissing && !oldValue {
                invalidateEncodingBinding()
                stopConversion(sourceChanged: true)
            }
        }
    }
    struct EncodingConversionRequest: Identifiable {
        let id = UUID()
        let documentID: UUID
        let bindingGeneration: Int
        let draftGeneration: Int
        let revision: Int
        let originalFormat: MarkdownFileFormat
    }

    @Published private(set) var encodingConversionRequest: EncodingConversionRequest?
    private var encodingBindingGeneration = 0
    private var draftGeneration = 0
    private var recoveredDraftGeneration: Int?
    private var declinedEncodingConversion = false
    private let confirmEncodingConversion: @MainActor (String) -> Bool
    private var fileIdentity: DocumentFileIdentity?
    private var copyFileReference: DocumentCopyFileReference?
    var copySaveIO = DocumentCopySaveIO()
    private var isSaving = false
    private var approvedDiskVersion: ExternalConflictComparison.DiskVersion?
    private var requiresConflictReview = false
    private var autosaveError: DocumentFileAccessError?
    private let recoveryRepository: (any DocumentRecoveryWriting)?
    // The on-disk intent keeps its original destination, baseline and output
    // format even if a failed save is followed by another draft checkpoint.
    private var linkedSaveCheckpoint: DocumentRecoverySnapshot?
    private var linkedSaveRepairHash: Data?
    var offersLinkedSaveRepair: Bool { linkedSaveRepairHash != nil }
    var linkedSaveWrite: @MainActor (Data, FileHandle, Int?) throws -> Void = DocumentLinkedSaveFile.write
    var linkedSaveDidCheckpoint: @MainActor () throws -> Void = {}
    private let historyRepository: DocumentHistoryRepository?
    private let keepsLocalHistory: @MainActor () -> Bool
    private var historyFileID: DocumentHistoryFileID?
    private var historyLineage = UUID()
    private(set) var recoveryID = UUID()
    var windowFrame: String? { didSet { if windowFrame != oldValue { scheduleRecovery() } } }
    private var recoveryTask: Task<Void, Never>?
    private var recoveryErrorReported = false
    private var isClosed = false {
        didSet {
            if oldValue != isClosed { editorSession.invalidatePasteContext(isOpen: !isClosed) }
        }
    }
    @Published var alert: DocumentAlert?
    private var headingNavigationTask: Task<Void, Never>?
    @Published var jumpLine: Int?
    @Published var jumpHeadingID: String?
    private(set) var animatesPreviewHeadingJump = false
    @Published var jumpFraction: Double?
    /// Mode-switch viewport anchors, one per destination surface so the
    /// outgoing view can never consume the incoming view's target during the
    /// transition. They take precedence over the single-target jump bindings
    /// above and are consumed once applied.
    @Published var editorJumpAnchor: ViewportAnchor?
    @Published var previewJumpAnchor: ViewportAnchor?
    /// A source line for the editor to select, sent by a preview gutter click;
    /// the editor clears it once applied.
    @Published var editorLineSelection: LineSelectionRequest?
    let previewTableColumnWidths = PreviewTableColumnWidths()
    @Published private(set) var documentIdentity = UUID() {
        didSet {
            if oldValue != documentIdentity {
                editorSession.invalidatePasteContext()
                previewTableColumnWidths.removeAll()
            }
        }
    }
    /// True while the backing file has changed on disk under unsaved edits and
    /// the user has not chosen a side yet. While set, autosave is suspended and
    /// every save request re-presents the conflict prompt instead of writing.
    @Published private(set) var hasExternalConflict = false
    /// Asks the window layer to present the external-change conflict prompt.
    /// Re-set (new identity) each time the prompt must appear; cleared when
    /// the user resolves it.
    @Published var externalConflictRequest: ExternalConflictRequest?
    /// Set when a clean document should reload externally changed content.
    /// `ContentView` observes it, captures the live viewport anchor of the
    /// active surface, and completes the reload via `completeExternalReload`,
    /// so the window keeps showing the same content position.
    @Published private(set) var pendingExternalReload: UUID?
    /// Set by Find menu commands; observed by `ContentView`, which dispatches the
    /// action to whichever surface (editor or preview) is currently active.
    @Published var findCommand: FindCommand?
    /// Set by Mode menu commands; observed by `ContentView`, which dispatches the
    /// action through the same viewport-preserving transition path as the toolbar.
    @Published var modeCommand: ModeCommand?
    @Published var formatCommand: MarkdownFormatCommand?
    /// Read-mode formatting first reveals the source target without editing it.
    @Published var showsFormattingTargetNotice = false
    @Published var tableEditingRejection: MarkdownTableEditing.Rejection?
    @Published var formatRejection: L10nKey?
    @Published var pasteNotice: MarkdownPasteNotice?

    func requestFormat(_ action: MarkdownEditing.Action) {
        if editorSession.textView?.hasMarkedText() == true { return }
        // Focus can arrive before the new editor has visible geometry. Ignore
        // repeated commands while its first source-target reveal is pending;
        // never queue an edit to run later without a fresh user command.
        guard !editorSession.revealSelectionOnNextHost else { return }
        if let editor = editorSession.textView, let window = editor.window {
            // A find field or Settings control owns the keyboard in Write mode.
            guard window.firstResponder === editor else { return }
            showsFormattingTargetNotice = false
            formatCommand = MarkdownFormatCommand(action: action)
            return
        }
        // Rendered selection is not a source range: repeated text, links and
        // formula output cannot be mapped by guessing. The first command only
        // reveals the retained source selection. A new command after the user
        // sees/focuses that target is required to edit it.
        formatCommand = nil
        showsFormattingTargetNotice = true
        editorSession.revealSelectionOnNextHost = true
        requestMode(.write)
    }

    /// Reuse Read's reveal-first rule; a native field must never route table
    /// editing to the retained source text behind it.
    func requestTableEdit(_ action: MarkdownTableEditing.Action) {
        if let field = NSApp.keyWindow?.firstResponder as? NSTextView,
           field !== editorSession.textView { return }
        requestFormat(.tableEdit(action))
    }

    /// The document's undo history. The window hands it to the Edit menu and the
    /// editor's text view registers its edits on it, so all three share one
    /// stack that belongs to the document rather than to any one view.
    let undoManager = StructuredEditUndoManager()
    /// The editor text system — one text view for the document's lifetime,
    /// re-hosted by every editor it mounts. Its undo actions target that view,
    /// so keeping it here is what keeps them valid across mode switches.
    private(set) lazy var editorSession: MarkdownEditorSession = {
        let session = MarkdownEditorSession(undoManager: undoManager)
        // Read mode: undo/redo (and checkbox toggles) still edit the unmounted
        // text view; its text is the document's.
        session.onPasteNotice = { [weak self] notice in self?.pasteNotice = notice }
        session.onUnmountedTextChange = { [weak self] text in
            self?.text = text
        }
        session.onTableEditingResult = { [weak self] rejection in
            self?.formatRejection = nil
            self?.tableEditingRejection = rejection
        }
        session.onFormatRejection = { [weak self] key in
            self?.tableEditingRejection = nil
            self?.formatRejection = key
        }
        return session
    }()

    private let renderer = MarkdownRenderer()
    private let renderWorker: DocumentRenderWorker
    private var renderTask: Task<Void, Never>?
    private var renderDebounceTask: Task<Void, Never>?
    private var isDebouncingRender = false
    private var preparingDerivedArtifact: UUID?
    /// Retains the in-flight PDF export for its (asynchronous) lifetime; cleared
    /// when the export completes. PDF is a derived artifact — exporting never
    /// touches `fileURL`, `isDirty`, or autosave.
    private var pdfExporter: PDFExporting?
    private let pdfDestinationPicker: @MainActor (String) -> URL?
    /// Resolves the destination for a self-contained HTML export. Injected so the
    /// flow can be tested without the modal `NSSavePanel`.
    private let htmlDestinationPicker: @MainActor (String) -> URL?
    private let pdfExporterFactory: (@MainActor (URL, ExportProfile) -> PDFExporting)?
    /// Supplies the export profile (page geometry, page numbers, headers/footers)
    /// applied to PDF export and Print. Injected so tests can pin a profile; the
    /// app wires it to the live `AppSettings` value.
    private let exportProfileProvider: @MainActor () -> ExportProfile
    /// Supplies the citation/equation-numbering preferences that feed the render
    /// config. Injected so tests can pin them; the app wires it to live settings.
    private let renderConfigProvider: @MainActor () -> (citationStyle: CitationStyle, numberAllEquations: Bool)
    private let syntaxConfigProvider: @MainActor () -> (InlineFeatures, AlertLanguage)
    /// Resolves user-facing alert copy from the app's localization table, so
    /// document alerts follow the app language. Injected (the app wires it to
    /// `AppSettings.text(_:)`); defaults to the English table for tests.
    private let alertTextProvider: @MainActor (L10nKey) -> String
    /// Resolves the destination for the first save of an untitled document.
    /// Injected so the save-before-attachment flow can be tested without the
    /// modal `NSSavePanel`.
    private let saveLocationPicker: @MainActor (String) -> URL?
    @Published private(set) var isWorkingOnAttachments = false
    /// Injectable asynchronous boundary; production work never decodes on MainActor.
    var attachmentWorker: @Sendable (AttachmentCollection.Job) async -> AttachmentCollection.Output = { job in
        await Task.detached(priority: .userInitiated) { job.run() }.value
    }
    private let confirmExternalAttachmentDirectory: (@MainActor (URL) -> Bool)?
    /// Approval belongs to this document and exact resolved target, for this session.
    private var approvedAttachmentDestinations: Set<AttachmentApproval> = []
    private struct AttachmentApproval: Hashable {
        let document: URL
        let directory: URL
    }
    /// Retains the in-flight print job for its (asynchronous) lifetime; cleared
    /// when printing completes. Like PDF export, printing is a derived artifact —
    /// it never touches `fileURL`, `isDirty`, or autosave.
    private var documentPrinter: DocumentPrinting?
    private let documentPrinterFactory: @MainActor () -> DocumentPrinting
    private enum ConversionState {
        case choosingDestination(UUID)
        case running(UUID, DocumentExportFormat, DocumentConverting)
        case sourceChanged

        var operationID: UUID? {
            switch self {
            case .choosingDestination(let id), .running(let id, _, _): id
            case .sourceChanged: nil
            }
        }
    }
    @Published private var conversion: ConversionState?
    var convertingFormat: DocumentExportFormat? {
        guard case .running(_, let format, _) = conversion else { return nil }
        return format
    }
    var conversionStoppedForSourceChange: Bool {
        if case .sourceChanged = conversion { return true }
        return false
    }

    private let documentConverterFactory: @MainActor () -> DocumentConverting
    /// Whether an external Pandoc binary is available (gates DOCX/EPUB export).
    private let pandocAvailabilityProvider: @MainActor () -> Bool
    /// Resolves the destination for a DOCX/EPUB export. Injected for testability.
    private let conversionDestinationPicker: (@MainActor (DocumentExportFormat, String) -> URL?)?

    /// True while any derived-artifact job (PDF export, Print, or DOCX/EPUB
    /// conversion) is in flight. All export/print operations are mutually
    /// exclusive — each produces a file from the document's current state — so each
    /// guards on this, including the background preparation stage.
    var isProducingDerivedArtifact: Bool {
        preparingDerivedArtifact != nil || pdfExporter != nil || documentPrinter != nil || conversion?.operationID != nil
    }
    private var isLoading = false
    private var autosaveTask: Task<Void, Never>?
    private var autosaveDeadlineTask: Task<Void, Never>?
    private var autosaveExecution: Task<Void, Never>?
    private var autosaveEpoch = 0
    private var autosaveIdleID: UUID?
    private var autosaveDeadlineID: UUID?
    private(set) var autosaveExecutionID: UUID?
    private let autosaveDelay: TimeInterval
    private let maximumAutosaveDelay: TimeInterval
    private let recoveryDelay: TimeInterval
    /// Watches the backing file for external modification/replacement/deletion.
    /// Created lazily on first load/save of a file-backed document; injected so
    /// tests can drive events deterministically.
    private let fileWatcherFactory: @MainActor () -> DocumentFileWatching
    private let externalChangeIO: ExternalChangeIO?
    private var fileWatcher: DocumentFileWatching?
    private var watcherGeneration = 0
    private var watcherObservation = 0
    /// Fingerprint of the last content this app read from or wrote to the
    /// backing file. The reference every external event and every write is
    /// checked against, so nothing is silently overwritten or needlessly
    /// reloaded.
    private(set) var lastKnownFingerprint: DocumentFileFingerprint?
    /// Carries the user's approval through asynchronous viewport capture.
    private(set) var pendingConflictReload: ExternalConflictComparison?
    /// Coalesces the full-document render that feeds the preview/stats so a burst
    /// of typing renders once when the user pauses instead of synchronously on
    /// every keystroke. Bumped on each schedule so only the latest one fires.
    private var renderGeneration = 0
    private var hasPendingRender = false
    private let renderDebounce: Duration = .milliseconds(120)
    /// Counts the text changes that can move a task to another line, which is
    /// every change but `toggleTask`'s. A preview's line numbers mean something
    /// only in the revision it was rendered from.
    private(set) var sourceLineRevision = 0
    /// Unlike source-line mapping, this also advances for task checkbox edits.
    private var textMutationRevision = 0
    /// The `sourceLineRevision` of the text `rendered` was built from. Always
    /// set together with `rendered`, whose publication carries it to the preview.
    private(set) var renderedSourceLineRevision = 0
    private(set) var renderedTextMutationRevision = 0
    private(set) var renderedEditableFormulaLines: Set<Int> = []

    var baseURL: URL? {
        fileURL?.deletingLastPathComponent()
    }

    /// Localized alert copy, with the file name/format interpolated when the
    /// table string is parameterized.
    private func alertText(_ key: L10nKey) -> String {
        alertTextProvider(key)
    }

    private func alertText(_ key: L10nKey, _ argument: String) -> String {
        String(format: alertTextProvider(key), argument)
    }

    var displayTitle: String {
        let name = fileURL?.lastPathComponent ?? "Untitled.md"
        return isDirty ? "\(name) *" : name
    }

    init(
        pdfDestinationPicker: @escaping @MainActor (String) -> URL? = DocumentStore.presentPDFDestination,
        htmlDestinationPicker: @escaping @MainActor (String) -> URL? = DocumentStore.presentHTMLDestination,
        pdfExporterFactory: (@MainActor (URL, ExportProfile) -> PDFExporting)? = nil,
        documentPrinterFactory: @escaping @MainActor () -> DocumentPrinting = { DocumentPrinter() },
        documentConverterFactory: @escaping @MainActor () -> DocumentConverting = { PandocConverter() },
        pandocAvailabilityProvider: @escaping @MainActor () -> Bool = { PandocConverter.isAvailable() },
        conversionDestinationPicker: (@MainActor (DocumentExportFormat, String) -> URL?)? = nil,
        saveLocationPicker: @escaping @MainActor (String) -> URL? = DocumentStore.presentSaveLocation,
        confirmExternalAttachmentDirectory: (@MainActor (URL) -> Bool)? = nil,
        exportProfileProvider: @escaping @MainActor () -> ExportProfile = { .default },
        renderConfigProvider: @escaping @MainActor () -> (citationStyle: CitationStyle, numberAllEquations: Bool) = { (.authorYear, false) },
        syntaxConfigProvider: @escaping @MainActor () -> (InlineFeatures, AlertLanguage) = { (.init(), .english) },
        alertTextProvider: @escaping @MainActor (L10nKey) -> String = { L10n.text($0, language: .english) },
        fileWatcherFactory: @escaping @MainActor () -> DocumentFileWatching = { DispatchSourceFileWatcher() },
        recoveryRepository: (any DocumentRecoveryWriting)? = nil,
        historyRepository: DocumentHistoryRepository? = nil,
        keepsLocalHistory: @escaping @MainActor () -> Bool = { true },
        autosaveDelay: TimeInterval = 5,
        maximumAutosaveDelay: TimeInterval = 30,
        recoveryDelay: TimeInterval = 1,
        confirmEncodingConversion: @escaping @MainActor (String) -> Bool = { _ in false },
        renderWorker: DocumentRenderWorker = DocumentRenderWorker(),
        externalChangeIO: ExternalChangeIO? = nil
    ) {
        self.pdfDestinationPicker = pdfDestinationPicker
        self.htmlDestinationPicker = htmlDestinationPicker
        self.pdfExporterFactory = pdfExporterFactory
        self.documentPrinterFactory = documentPrinterFactory
        self.documentConverterFactory = documentConverterFactory
        self.pandocAvailabilityProvider = pandocAvailabilityProvider
        self.conversionDestinationPicker = conversionDestinationPicker
        self.saveLocationPicker = saveLocationPicker
        self.confirmExternalAttachmentDirectory = confirmExternalAttachmentDirectory
        self.exportProfileProvider = exportProfileProvider
        self.renderConfigProvider = renderConfigProvider
        self.syntaxConfigProvider = syntaxConfigProvider
        self.alertTextProvider = alertTextProvider
        self.fileWatcherFactory = fileWatcherFactory
        self.recoveryRepository = recoveryRepository
        self.historyRepository = historyRepository
        self.keepsLocalHistory = keepsLocalHistory
        self.autosaveDelay = autosaveDelay
        self.maximumAutosaveDelay = maximumAutosaveDelay
        self.recoveryDelay = recoveryDelay
        self.confirmEncodingConversion = confirmEncodingConversion
        self.renderWorker = renderWorker
        self.externalChangeIO = externalChangeIO

        let starterText = Self.starterMarkdown
        text = starterText
        rendered = renderer.render(starterText, assetMode: .appScheme, remoteResourcePolicy: .blocked)
        renderedRemoteResourceContextToken = remoteResourceContextToken
    }

    /// True when this store still holds the untouched starter document, i.e. it
    /// has never been saved to disk and has no unsaved edits. Such a window can
    /// be reused to load a freshly opened file instead of spawning a new one.
    /// A provisional input-method buffer belongs to this window even before it
    /// reaches `text` and marks the document dirty.
    var isReusableEmptyDocument: Bool {
        fileURL == nil && !isDirty && text == Self.starterMarkdown
            && editorSession.textView?.hasMarkedText() != true
    }

    /// Read-only editor capture. In particular, do not refresh a moved source or
    /// save an untitled draft as a side effect of creating a copy.
    func captureCopySource() throws -> DocumentCopySource {
        guard !isClosed, !backingFileMissing else { throw DocumentCopyFlowError.unavailable }
        guard editorSession.textView?.hasMarkedText() != true else { throw DocumentCopyFlowError.composing }
        guard let fileURL else { throw DocumentCopyFlowError.untitled }
        return DocumentCopySource(documentID: documentIdentity, revision: textMutationRevision,
                                  text: text, format: fileFormat, url: fileURL, identity: fileIdentity)
    }

    @discardableResult
    func save() -> Bool {
        performSave()
    }

    private func performSave(automatically: Bool = false) -> Bool {
        guard !isSaving, !isClosed else { return false }
        isSaving = true
        defer {
            isSaving = false
            // A timer may expire during a modal picker or encoding prompt.
            if !automatically, isDirty, autosaveDeadlineID == nil, autosaveExecutionID == nil {
                scheduleAutosaveIfNeeded()
            }
        }
        // An unresolved external conflict blocks every write; asking again is
        // the only honest response to another ⌘S.
        if hasExternalConflict {
            guard !automatically else { return false }
            reviewExternalConflict()
            if isExternalConflictDeferred, backingFileMissing {
                hasExternalConflict = false
                return presentSaveLocationAndWrite()
            }
            return false
        }
        if let result = refreshFileLocation() {
            switch result {
            case .success(let url):
                if requiresConflictReview {
                    if isDirty { raiseExternalConflict() }
                    else { beginExternalReload() }
                    return false
                }
                return write(to: url, writingBackingFile: true, automatically: automatically)
            case .failure(let error):
                guard !automatically else {
                    reportSaveFailure(error, at: fileURL, automatically: true)
                    return false
                }
                if error is CancellationError { return false }
            }
        }
        return !automatically && presentSaveLocationAndWrite()
    }

    func requestMode(_ mode: EditorMode) {
        modeCommand = ModeCommand(mode)
    }

    /// Prompts for a destination and writes there. Backs the first save of an
    /// untitled document (`save()` falls through to it). No longer exposed as a
    /// menu command — relocating an existing file is left to the Finder.
    @discardableResult
    private func presentSaveLocationAndWrite() -> Bool {
        func entryPath(_ url: URL) -> String {
            url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
        }
        let vacantBackingURL = fileURL.flatMap { url -> URL? in
            var entry = stat()
            guard backingFileMissing, lstat(url.path, &entry) != 0, errno == ENOENT else { return nil }
            return url
        }
        let vacantParent = vacantBackingURL.flatMap { try? DocumentSaveDestination.Directory(containing: $0) }
        let startingDocument = documentIdentity
        let startingRevision = textMutationRevision
        let startingFormat = fileFormat
        let startingURL = fileURL
        let startingEntry = startingURL.map(entryPath)
        guard let url = saveLocationPicker(fileURL?.lastPathComponent ?? "Untitled.md") else {
            return false
        }
        guard !isClosed, !hasExternalConflict, startingDocument == documentIdentity,
              startingRevision == textMutationRevision, startingFormat == fileFormat,
              startingURL == fileURL else { return false }
        let selectedPath = entryPath(url)
        let writingBackingFile = startingURL?.path == url.path || startingEntry == selectedPath
        let reusesVacantPath = vacantBackingURL != nil && writingBackingFile
        if reusesVacantPath {
            do {
                guard let vacantParent else { throw DocumentFileAccessError.identityChanged }
                try vacantParent.validate()
                guard try DocumentSaveDestination.Directory(containing: url).identity == vacantParent.identity else {
                    throw DocumentFileAccessError.identityChanged
                }
            } catch {
                reportSaveFailure(error, at: url, automatically: false)
                persistRecoveryNow()
                return false
            }
        }
        return write(to: url, writingBackingFile: writingBackingFile,
                     requiresVacantDestination: reusesVacantPath)
    }

    /// Default save-location picker: the standard `NSSavePanel` for Markdown.
    private static func presentSaveLocation(defaultName: String) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = Self.markdownTypes
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = defaultName
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    /// Validation/copying runs off MainActor. Passing an insertion range applies
    /// the result through the retained text system, as a single native undo step.
    func insertImageAttachments(_ sources: [ImageAttachmentSource], folder: String,
                                handling: ImageFileHandling = .copy,
                                insertionRange: NSRange? = nil, expectedText: String? = nil) async -> String? {
        guard !sources.isEmpty, !isWorkingOnAttachments, !isClosed,
              !hasExternalConflict, !backingFileMissing,
              editorSession.textView?.hasMarkedText() != true,
              expectedText.map({ (text as NSString).isEqual(to: $0) }) ?? true else { return nil }
        let identity = documentIdentity, revision = textMutationRevision
        let selection = editorSession.textView?.selectedRange()
        let needsFolder = handling == .copy || sources.contains { if case .imageData = $0 { return true }; return false }
        if needsFolder, fileURL == nil { guard save(), fileURL != nil else { return nil } }
        let url = fileURL
        guard attachmentSnapshotIsCurrent(identity, revision: revision, url: url),
              selection == editorSession.textView?.selectedRange() else { return nil }
        let destination: AttachmentCollection.Destination?
        if needsFolder {
            guard let resolved = attachmentDestination(folder: folder) else { return nil }
            destination = resolved
        } else { destination = nil }
        guard attachmentSnapshotIsCurrent(identity, revision: revision, url: url) else { return nil }
        isWorkingOnAttachments = true
        defer { isWorkingOnAttachments = false }
        let output = await attachmentWorker(.insert(sources, handling, destination))
        refreshFileLocation()
        guard attachmentSnapshotIsCurrent(identity, revision: revision, url: url),
              selection == editorSession.textView?.selectedRange() else {
            reportAttachments(output, adopted: false, collection: false); return nil
        }
        if let range = insertionRange, !output.text.isEmpty {
            let original = text as NSString
            guard range.location != NSNotFound, range.location >= 0, range.length >= 0,
                  range.location <= original.length, range.length <= original.length - range.location,
                  applyAttachmentEdit(changing: text,
                      to: original.replacingCharacters(in: range, with: output.text)) else {
                reportAttachments(output, adopted: false, collection: false); return nil
            }
            editorSession.textView?.setSelectedRange(NSRange(location: range.location + output.text.utf16.count, length: 0))
        }
        if !output.issues.isEmpty { reportAttachments(output, adopted: true, collection: false) }
        return output.text.isEmpty ? nil : output.text
    }

    func collectLocalImages(folder: String) async {
        guard !isWorkingOnAttachments, !isClosed, !hasExternalConflict, !backingFileMissing,
              editorSession.textView?.hasMarkedText() != true else { return }
        let identity = documentIdentity, revision = textMutationRevision
        let source = text
        if fileURL == nil { guard save(), fileURL != nil else { return } }
        let url = fileURL
        guard let destination = attachmentDestination(folder: folder),
              attachmentSnapshotIsCurrent(identity, revision: revision, url: url) else { return }
        isWorkingOnAttachments = true
        defer { isWorkingOnAttachments = false }
        let output = await attachmentWorker(.collect(source, destination))
        refreshFileLocation()
        guard attachmentSnapshotIsCurrent(identity, revision: revision, url: url),
              applyAttachmentEdit(changing: source, to: output.text) else {
            reportAttachments(output, adopted: false, collection: true); return
        }
        reportAttachments(output, adopted: true, collection: true)
    }

    private func applyAttachmentEdit(changing current: String, to updated: String) -> Bool {
        // An explicit group also works when a caller disables groupsByEvent.
        // Keep the entire collection separate from the preceding native typing.
        undoManager.beginUndoGrouping()
        defer { undoManager.endUndoGrouping() }
        return editorSession.applyUndoableEdit(changing: current, to: updated)
    }

    private func attachmentSnapshotIsCurrent(_ identity: UUID, revision: Int, url: URL?) -> Bool {
        !Task.isCancelled && !isClosed && documentIdentity == identity && textMutationRevision == revision && fileURL == url &&
            !hasExternalConflict && !backingFileMissing && editorSession.textView?.hasMarkedText() != true
    }

    private func attachmentDestination(folder: String) -> AttachmentCollection.Destination? {
        guard let baseURL, let fileURL else { return nil }
        let destination = ImageAttachmentManager.destination(toFolder: folder, documentDirectory: baseURL)
        var approvedDirectory: URL?
        if destination.isExternal {
            let approval = AttachmentApproval(document: fileURL.standardizedFileURL, directory: destination.directory)
            if !approvedAttachmentDestinations.contains(approval) {
                let confirmed = confirmExternalAttachmentDirectory?(destination.directory)
                    ?? presentExternalAttachmentConfirmation(destination.directory)
                guard confirmed else { return nil }
                approvedAttachmentDestinations.insert(approval)
            }
            approvedDirectory = destination.directory
        }
        return AttachmentCollection.Destination(documentDirectory: baseURL, folder: folder,
                                                 approvedExternalDirectory: approvedDirectory)
    }

    private func reportAttachments(_ output: AttachmentCollection.Output, adopted: Bool, collection: Bool) {
        var lines = [alertText(.attachmentWrittenCount, String(output.written))]
        if !adopted { lines.append(alertText(.attachmentStale)) }
        else { lines.append(alertText(.attachmentReferenceCount, String(output.references))) }
        if collection { lines.append(alertText(.attachmentCollectionScope)) }
        for issue in output.issues.prefix(8) {
            let reason = alertText(issue.reason)
            lines.append(issue.name.isEmpty ? reason : "\(reason): \(issue.name)")
        }
        if output.issues.count > 8 { lines.append(alertText(.alertHTMLExportMoreImages, String(output.issues.count - 8))) }
        alert = DocumentAlert(message: alertText(.attachmentReport), detail: lines.joined(separator: "\n\n"))
    }

    private func presentExternalAttachmentConfirmation(_ directory: URL) -> Bool {
        let prompt = NSAlert()
        prompt.alertStyle = .warning
        prompt.messageText = alertText(.alertExternalAttachmentDirectory)
        prompt.informativeText = alertText(.alertExternalAttachmentDirectoryDetail, directory.path)
        prompt.addButton(withTitle: alertText(.cancel))
        prompt.addButton(withTitle: alertText(.useAttachmentFolder))
        return prompt.runModal() == .alertSecondButtonReturn
    }

    /// Exports the rendered preview to a paginated PDF chosen by the user. This
    /// is a derived artifact, not the document's on-disk form: it does NOT change
    /// `fileURL` or `isDirty`, and Save As… still writes Markdown source. The
    /// current text is captured and rendered off the main actor, then
    /// an offscreen `PDFExporter` renders and writes the file; failures surface
    /// through the normal `alert` path.
    func exportPDF() async {
        // Ignore a second request while an export or print is still in flight;
        // otherwise the new exporter would replace the retained one and abandon
        // the first. Print and Export are mutually exclusive.
        guard !isClosed, !isProducingDerivedArtifact else { return }

        onRemoteImageBackingChanged?()
        let contextToken = remoteResourceContextToken
        guard let url = pdfDestinationPicker(pdfFileName) else { return }
        onRemoteImageBackingChanged?()
        guard resourceContextIsCurrent(contextToken), !isProducingDerivedArtifact, allowsExport(to: url) else {
            return
        }

        let preparationID = UUID()
        preparingDerivedArtifact = preparationID
        defer { if preparingDerivedArtifact == preparationID { preparingDerivedArtifact = nil } }
        let baseURL = self.baseURL
        let exportDocumentTitle = self.exportDocumentTitle
        let profile = exportProfileProvider()
        let snapshot = makeRenderSnapshot()
        let remoteImageBlockedLabel = alertText(.remoteImageBlocked)
        let rendered = await renderWorker.render(snapshot)
        refreshInheritedRemoteImages()
        guard resourceContextIsCurrent(contextToken), allowsExport(to: url) else { return }

        let exporter = pdfExporterFactory?(url, profile) ?? PDFExporter(destinationURL: url, profile: profile,
            canWriteDestination: { [weak self] in
                guard let self else { return false }
                return !self.exportDestinationIsSource(url)
            })
        pdfExporter = exporter
        exporter.export(
            html: rendered.html,
            outline: rendered.outline,
            baseURL: baseURL,
            remoteResourcePolicy: snapshot.remoteResourcePolicy,
            documentTitle: exportDocumentTitle,
            remoteImageBlockedLabel: remoteImageBlockedLabel
        ) { [weak self] result in
            guard let self, self.resourceContextIsCurrent(contextToken) else { return }
            self.pdfExporter = nil
            if case let .failure(error) = result {
                let detail = if case .sourceDestination = error as? PDFExporter.ExportError {
                    self.alertText(.alertExportSourceDestination)
                } else { error.localizedDescription }
                self.alert = DocumentAlert(
                    message: self.alertText(.alertCouldNotExport, url.lastPathComponent),
                    detail: detail
                )
            }
        }
    }

    /// Prints the rendered preview through the system print dialog. Like
    /// `exportPDF()`, this captures and renders the current text asynchronously.
    /// It never changes
    /// `fileURL`, `isDirty`, or autosave. Print and Export share the
    /// `isProducingDerivedArtifact` guard, so they are mutually exclusive.
    /// Failures surface through the normal `alert` path.
    func print() async {
        guard !isClosed, !isProducingDerivedArtifact else { return }
        onRemoteImageBackingChanged?()
        let contextToken = remoteResourceContextToken

        let preparationID = UUID()
        preparingDerivedArtifact = preparationID
        defer { if preparingDerivedArtifact == preparationID { preparingDerivedArtifact = nil } }
        let baseURL = self.baseURL
        let exportDocumentTitle = self.exportDocumentTitle
        let profile = exportProfileProvider()
        let snapshot = makeRenderSnapshot()
        let remoteImageBlockedLabel = alertText(.remoteImageBlocked)
        let rendered = await renderWorker.render(snapshot)
        refreshInheritedRemoteImages()
        guard resourceContextIsCurrent(contextToken) else { return }

        let printer = documentPrinterFactory()
        documentPrinter = printer
        printer.print(
            html: rendered.html,
            outline: rendered.outline,
            baseURL: baseURL,
            remoteResourcePolicy: snapshot.remoteResourcePolicy,
            profile: profile,
            documentTitle: exportDocumentTitle,
            remoteImageBlockedLabel: remoteImageBlockedLabel
        ) { [weak self] result in
            guard let self, self.resourceContextIsCurrent(contextToken) else { return }
            self.documentPrinter = nil
            if case let .failure(error) = result {
                self.alert = DocumentAlert(
                    message: self.alertText(.alertCouldNotPrint),
                    detail: error.localizedDescription
                )
            }
        }
    }

    /// Exports the rendered preview as a single self-contained HTML file chosen by
    /// the user, with local images inlined so the file is portable and opens
    /// offline. Images that stay outside the file are named in a notice once it is
    /// written. Like PDF export and Print this is a derived artifact: it does NOT
    /// change `fileURL`, `isDirty`, or autosave. A snapshot is rendered in the
    /// background before writing. Mutually exclusive with the
    /// other export/print jobs (it no-ops while one is in flight).
    func exportHTML() async {
        guard !isClosed, !isProducingDerivedArtifact else { return }

        let contextToken = remoteResourceContextToken
        guard let url = htmlDestinationPicker(htmlFileName), resourceContextIsCurrent(contextToken),
              !isProducingDerivedArtifact, allowsExport(to: url) else {
            return
        }

        let preparationID = UUID()
        preparingDerivedArtifact = preparationID
        defer { if preparingDerivedArtifact == preparationID { preparingDerivedArtifact = nil } }
        let snapshot = makeRenderSnapshot()
        // The worker also performs file reads, bounded decoding and base64
        // encoding; the export keeps using the captured document/base URL.
        let export = await renderWorker.renderSelfContainedHTML(snapshot)
        guard resourceContextIsCurrent(contextToken), allowsExport(to: url) else { return }
        do {
            try export.html.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            alert = DocumentAlert(
                message: alertText(.alertCouldNotExport, url.lastPathComponent),
                detail: error.localizedDescription
            )
            return
        }
        if let notice = htmlExportNotice(for: export, fileName: url.lastPathComponent) {
            alert = notice
        }
    }

    /// How many image names each group of the HTML export notice lists.
    private static let maximumListedImages = 5

    /// Names known image omissions and explains the offline diagram boundary.
    /// Diagram presence alone does not establish that an image was omitted.
    /// Each image group is capped so remote images cannot hide a missing local one.
    private func htmlExportNotice(for export: SelfContainedHTMLBuilder.Output, fileName: String) -> DocumentAlert? {
        let localNames = export.unembeddedLocalImages.map { name in
            guard let reason = export.localImageFailures[name] else { return name }
            return "\(name) — \(alertText(reason.noticeKey))"
        }
        let groups = [
            (heading: alertText(.alertHTMLExportRemoteImages), names: export.remoteImages),
            (heading: alertText(.alertHTMLExportLocalImages), names: localNames)
        ].filter { !$0.names.isEmpty }
        guard !groups.isEmpty || export.containsDiagrams else { return nil }

        var sections = groups.map { group in
            var lines = [group.heading] + group.names.prefix(Self.maximumListedImages)
            if group.names.count > Self.maximumListedImages {
                lines.append(alertText(.alertHTMLExportMoreImages, String(group.names.count - Self.maximumListedImages)))
            }
            return lines.joined(separator: "\n")
        }
        if export.containsDiagrams {
            sections.append(alertText(.alertHTMLExportDiagramResources))
        }
        return DocumentAlert(
            message: alertText(groups.isEmpty ? .alertHTMLExported : .alertHTMLExportIncomplete, fileName),
            detail: sections.joined(separator: "\n\n")
        )
    }

    /// Exports the document to DOCX via an external Pandoc binary. No-op when Pandoc
    /// is unavailable (a guidance alert is shown instead).
    func exportDOCX() {
        exportConverted(to: .docx)
    }

    /// Exports the document to EPUB via an external Pandoc binary. No-op when Pandoc
    /// is unavailable (a guidance alert is shown instead).
    func exportEPUB() {
        exportConverted(to: .epub)
    }

    /// Export the committed editor text, including unsaved edits. Untitled
    /// documents use the converter's private directory for relative resources.
    private func exportConverted(to format: DocumentExportFormat) {
        guard !isClosed, !isProducingDerivedArtifact, !hasExternalConflict,
              pendingExternalReload == nil else { return }
        let formatName = format.fileExtension.uppercased()
        guard pandocAvailabilityProvider() else {
            alert = DocumentAlert(
                message: alertText(.alertPandocRequired, formatName),
                detail: alertText(.alertPandocRequiredDetail)
            )
            return
        }
        guard editorSession.textView?.hasMarkedText() != true else {
            alert = DocumentAlert(message: alertText(.conversionDestinationTitle, formatName),
                                  detail: alertText(.copyFinishComposition))
            return
        }
        refreshFileLocation()

        // The native picker runs a nested event loop. Reserve this operation
        // before showing it, so an edit, reload or another command cannot hand
        // its stale destination to the converter.
        let id = UUID()
        conversion = .choosingDestination(id)
        defer {
            if case .choosingDestination(let pendingID) = conversion, pendingID == id {
                conversion = nil
            }
        }
        let defaultName = conversionFileName(for: format)
        let destination = if let conversionDestinationPicker {
            conversionDestinationPicker(format, defaultName)
        } else {
            presentConversionDestination(format: format, defaultName: defaultName)
        }
        guard conversion?.operationID == id, let destination else { return }
        refreshFileLocation()
        guard conversion?.operationID == id else { return }
        guard editorSession.textView?.hasMarkedText() != true else {
            stopConversion(sourceChanged: true)
            return
        }
        guard allowsExport(to: destination) else { return }

        let converter = documentConverterFactory()
        conversion = .running(id, format, converter)
        converter.convert(
            markdown: text,
            format: format,
            resourceDirectory: baseURL,
            destination: destination
        ) { [weak self] result in
            guard let self, self.conversion?.operationID == id else { return }
            self.conversion = nil
            if case let .failure(error) = result {
                let detail = (error as? PandocConverter.ConversionError)?.detail(using: self.alertText)
                    ?? error.localizedDescription
                self.alert = DocumentAlert(
                    message: self.alertText(.alertCouldNotExport, destination.lastPathComponent),
                    detail: detail
                )
            } else {
                self.alert = DocumentAlert(
                    message: self.alertText(.alertExternalFormatExported, destination.lastPathComponent),
                    detail: self.alertText(.alertExternalFormatNetworkBoundary)
                )
            }
        }
    }

    /// Detach before canceling. A converter can call back synchronously when
    /// canceled or complete after a different operation has started.
    func cancelConversion() {
        stopConversion()
    }

    private func stopConversion(sourceChanged: Bool = false) {
        guard let conversion, !sourceChanged || conversion.operationID != nil else { return }
        self.conversion = sourceChanged ? .sourceChanged : nil
        if case .running(_, _, let converter) = conversion { converter.cancel() }
    }

    private func allowsExport(to destination: URL) -> Bool {
        guard exportDestinationIsSource(destination) else { return true }
        alert = DocumentAlert(message: alertText(.alertCouldNotExport, destination.lastPathComponent),
                              detail: alertText(.alertExportSourceDestination))
        return false
    }

    private func exportDestinationIsSource(_ destination: URL) -> Bool {
        guard let fileURL else { return false }
        let source = fileIdentity?.resolve(fallback: fileURL) ?? fileURL
        if source.resolvingSymlinksInPath() == destination.resolvingSymlinksInPath() { return true }
        var sourceInfo = stat()
        var destinationInfo = stat()
        return stat(source.path, &sourceInfo) == 0 && stat(destination.path, &destinationInfo) == 0
            && sourceInfo.st_dev == destinationInfo.st_dev && sourceInfo.st_ino == destinationInfo.st_ino
    }

    /// Default PDF file name: the document's name with a `.pdf` extension, or
    /// `Untitled.pdf` for a document that has never been saved.
    private var pdfFileName: String {
        guard let fileURL else { return "Untitled.pdf" }
        return fileURL.deletingPathExtension().lastPathComponent + ".pdf"
    }

    /// Default HTML file name: the document's name with an `.html` extension, or
    /// `Untitled.html` for a document that has never been saved.
    private var htmlFileName: String {
        guard let fileURL else { return "Untitled.html" }
        return fileURL.deletingPathExtension().lastPathComponent + ".html"
    }

    /// Default DOCX/EPUB file name: the document's base name with the format's
    /// extension, or `Untitled.<ext>` for a document that has never been saved.
    private func conversionFileName(for format: DocumentExportFormat) -> String {
        let base = fileURL?.deletingPathExtension().lastPathComponent ?? "Untitled"
        return "\(base).\(format.fileExtension)"
    }

    /// Document title used to resolve the `{title}` running-text token in exported
    /// PDFs: the file's base name without extension, or `Untitled` for an unsaved
    /// document.
    private var exportDocumentTitle: String {
        guard let fileURL else { return "Untitled" }
        return fileURL.deletingPathExtension().lastPathComponent
    }

    private static func presentPDFDestination(defaultName: String) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = defaultName
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    private static func presentHTMLDestination(defaultName: String) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.html]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = defaultName
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    private func presentConversionDestination(
        format: DocumentExportFormat,
        defaultName: String
    ) -> URL? {
        let panel = NSSavePanel()
        if let type = UTType(filenameExtension: format.fileExtension) {
            panel.allowedContentTypes = [type]
        }
        panel.title = alertText(.conversionDestinationTitle, format.fileExtension.uppercased())
        panel.message = alertText(.conversionDestinationNotice)
        panel.directoryURL = baseURL
        panel.allowsOtherFileTypes = false
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = defaultName
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    /// Relays a find action from a menu command to the active document surface.
    func requestFind(_ action: FindCommand.Action) {
        findCommand = FindCommand(action)
    }

    /// Wait for the current text, including unsaved edits in an already-open
    /// document. A newer link, a different document, or a close cancels this jump.
    func requestHeadingNavigation(_ fragment: String?) {
        headingNavigationTask?.cancel()
        headingNavigationTask = nil
        guard let fragment else { return }
        let identity = documentIdentity
        headingNavigationTask = Task { [weak self] in
            guard let self else { return }
            await self.flushPendingRender()
            guard !Task.isCancelled, !self.isClosed, self.documentIdentity == identity else { return }
            if fragment.isEmpty {
                self.editorJumpAnchor = nil
                self.previewJumpAnchor = nil
                self.jumpHeadingID = nil
                self.jumpLine = 1
                self.jumpFraction = 0
            } else if let heading = self.rendered.outline.heading(forID: fragment) {
                self.jump(to: heading)
            } else {
                self.alert = DocumentAlert(message: self.alertText(.alertHeadingNotFound),
                    detail: self.alertText(.alertHeadingNotFoundDetail, fragment))
            }
        }
    }

    func reportMissingLocalLink(_ url: URL) {
        alert = DocumentAlert(message: alertText(.alertCouldNotOpen, url.lastPathComponent),
                              detail: alertText(.recentDocumentMissingDetail))
    }

    func jump(to heading: Heading, animated: Bool = false) {
        headingNavigationTask?.cancel()
        headingNavigationTask = nil
        editorJumpAnchor = nil
        previewJumpAnchor = nil
        jumpFraction = nil
        jumpLine = heading.line
        animatesPreviewHeadingJump = animated
        jumpHeadingID = heading.id
    }

    /// Place the insertion point before changing hosts or handing keyboard
    /// focus to the editor. No later callback may reselect an obsolete range.
    func placePreviewCaret(_ hit: PreviewParagraphHit, for token: UUID) -> NSTextView? {
        guard resourceContextIsCurrent(token), hasCurrentResourcePreview,
              hit.revision == renderedTextMutationRevision, hit.revision == textMutationRevision,
              hit.line <= rendered.stats.lines,
              let range = hit.caret(in: text as NSString) else { return nil }
        let editor = editorSession.loadTextView(text: text)
        guard !editor.hasMarkedText(), (editor.string as NSString).isEqual(to: text) else { return nil }
        editor.setSelectedRange(range)
        return editor
    }

    struct PreviewFormulaTarget {
        fileprivate let identity: UUID
        let revision: Int
        let line: Int
        let edit: DisplayFormulaEdit?
    }

    enum PreviewFormulaResult { case applied, unchanged, requiresSource, stale }

    func previewFormulaTarget(line: Int, renderedAt revision: Int) -> PreviewFormulaTarget? {
        guard !isClosed, hasCurrentResourcePreview, revision == renderedTextMutationRevision,
              revision == textMutationRevision, line > 0, line <= rendered.stats.lines else { return nil }
        return PreviewFormulaTarget(identity: documentIdentity, revision: revision, line: line,
                                    edit: rendered.displayFormulaEdits[line])
    }

    func isCurrent(_ target: PreviewFormulaTarget) -> Bool {
        guard target.identity == documentIdentity,
              let current = previewFormulaTarget(line: target.line, renderedAt: target.revision) else { return false }
        return current.edit == target.edit
    }

    func applyPreviewFormula(_ target: PreviewFormulaTarget, replacement: String,
                             beforeMutation: () -> Bool = { true },
                             isReading: @escaping @MainActor () -> Bool) async -> PreviewFormulaResult {
        guard !Task.isCancelled, isReading(), isCurrent(target) else { return .stale }
        guard let edit = target.edit,
              let replacement = DisplayFormulaEdit.validatedReplacement(replacement) else { return .requiresSource }
        let currentText = text
        let source = currentText as NSString
        guard edit.range.location >= 0, edit.range.length >= 0, edit.range.location <= source.length,
              edit.range.length <= source.length - edit.range.location,
              (source.substring(with: edit.range) as NSString).isEqual(to: edit.source) else { return .stale }
        guard !(edit.source as NSString).isEqual(to: replacement) else { return .unchanged }

        // New TeX can turn this line into the previous table's row or link
        // definition. Reuse the renderer off the main actor to prove ownership
        // before authorizing the single native replacement.
        let proposed = source.replacingCharacters(in: edit.range, with: replacement)
        let candidate = await renderWorker.render(makeRenderSnapshot(text: proposed))
        guard !Task.isCancelled, isReading(), isCurrent(target) else { return .stale }
        let newRange = NSRange(location: edit.range.location, length: replacement.utf16.count)
        guard let mapped = candidate.displayFormulaEdits[target.line], mapped.range == newRange,
              (mapped.source as NSString).isEqual(to: replacement) else { return .requiresSource }
        guard beforeMutation() else { return .stale }

        let applied = await editorSession.applyPreviewFormulaEdit(changing: currentText, range: edit.range,
                                                                  replacement: replacement) {
            isReading() && self.isCurrent(target)
        }
        return applied ? .applied : .stale
    }

    /// Sets the task-list marker on the 1-based source `line` to `checked`,
    /// in response to a checkbox click in the preview. `revision` is the
    /// `sourceLineRevision` the clicked page was rendered from: the line is that
    /// page's number, so a request from any other revision is refused rather
    /// than applied to whatever task sits on that line now. The request is
    /// also validated before anything is written — the line must exist and must
    /// be a task item — so a malformed preview message can never corrupt
    /// unrelated text. Applying an absolute state (instead of flipping) keeps
    /// duplicate messages idempotent; re-render, dirty marking, and autosave
    /// ride the normal `text` pipeline. The change goes through the editor's
    /// text view, so it is one undoable step ordered with the user's typing.
    /// Returns whether the request was accepted; a caller must put a refused
    /// click's checkbox back, since no re-render follows it.
    @discardableResult
    func toggleTask(atLine line: Int, to checked: Bool, renderedAt revision: Int) -> Bool {
        guard revision == sourceLineRevision,
              let lineRange = Self.rangeOfLine(line, in: text),
              let updated = Self.settingTaskMarker(in: String(text[lineRange]), to: checked) else {
            return false
        }
        let toggled = text.replacingCharacters(in: lineRange, with: updated)
        // A repeated request for the state the line already has changes nothing,
        // and must not leave an empty step on the undo stack.
        guard toggled != text else { return true }
        if !editorSession.applyUndoableEdit(changing: text, to: toggled) {
            text = toggled
        }
        // A marker moves no line, so the page still addresses this text: a
        // second box clicked before the re-render lands is not a stale click.
        sourceLineRevision = revision
        // A checkbox click is a discrete action, not sustained typing: render
        // immediately so the preview reflects the toggle without debounce lag.
        renderImmediately()
        return true
    }

    /// Character range of the 1-based `line` (excluding its terminator),
    /// counting `\n`, `\r\n`, and `\r` as terminators — the same numbering
    /// `normalizedMarkdownLines` gives the renderer's source-line metadata.
    private static func rangeOfLine(_ line: Int, in text: String) -> Range<String.Index>? {
        guard line >= 1 else { return nil }

        var lineNumber = 1
        var lineStart = text.startIndex
        var index = text.startIndex

        while index < text.endIndex {
            let character = text[index]
            // "\r\n" is a single Character in Swift, so each terminator is
            // one grapheme regardless of style.
            if character == "\n" || character == "\r" || character == "\r\n" {
                if lineNumber == line {
                    return lineStart..<index
                }
                lineNumber += 1
                index = text.index(after: index)
                lineStart = index
            } else {
                index = text.index(after: index)
            }
        }

        return lineNumber == line ? lineStart..<text.endIndex : nil
    }

    /// Rewrites the task marker of a single source line to `checked`,
    /// returning `nil` when the line is not a task-list item. Mirrors the
    /// renderer's task syntax: optional leading whitespace and blockquote
    /// `>` prefixes, a `-`/`*`/`+` bullet, one space, then `[ ]`, `[x]`, or
    /// `[X]` followed by a space. Only the mark character changes.
    private static func settingTaskMarker(in line: String, to checked: Bool) -> String? {
        var index = line.startIndex

        // Skip indentation and blockquote prefixes (e.g. "  > > - [ ] x").
        while index < line.endIndex, line[index] == " " || line[index] == "\t" || line[index] == ">" {
            index = line.index(after: index)
        }

        guard index < line.endIndex, "-*+".contains(line[index]) else { return nil }
        index = line.index(after: index)
        guard index < line.endIndex, line[index] == " " else { return nil }
        index = line.index(after: index)

        guard index < line.endIndex, line[index] == "[" else { return nil }
        let markIndex = line.index(after: index)
        guard markIndex < line.endIndex, " xX".contains(line[markIndex]) else { return nil }
        let closeIndex = line.index(after: markIndex)
        guard closeIndex < line.endIndex, line[closeIndex] == "]" else { return nil }
        let spaceIndex = line.index(after: closeIndex)
        guard spaceIndex < line.endIndex, line[spaceIndex] == " " else { return nil }

        var updated = line
        updated.replaceSubrange(markIndex...markIndex, with: checked ? "x" : " ")
        return updated
    }

    func open(_ url: URL) {
        let target = DocumentLinkTarget(url)
        if load(from: target.fileURL) {
            requestHeadingNavigation(target.fragment)
        }
    }

    func matchesFolderFile(_ file: FolderIndex.File) -> Bool {
        guard !isClosed, !backingFileMissing, let copyFileReference else { return false }
        // The open descriptor keeps this inode alive, even after a replacement at its path.
        return file.matches(copyFileReference.identity)
    }

    func matchesFolderFile(at url: URL) -> Bool {
        guard fileIdentity?.isFolderFile == true, let copyFileReference else { return false }
        return (try? copyFileReference.validate(at: url)) != nil
    }

    /// Explicitly opening a new file at the missing file's path frees that
    /// path for the new editor while keeping the previous editor as a draft.
    func detachUnavailableFolderDraft(replacedBy url: URL, verifiedReference: DocumentCopyFileReference? = nil) {
        guard backingFileMissing, let identity = fileIdentity, identity.isFolderFile,
              let fileURL else { return }
        let samePath = verifiedReference != nil ? fileURL.path == url.path
            : fileURL.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path
        guard samePath, let replacement = verifiedReference ?? (try? DocumentCopyFileReference.open(at: url)),
              !identity.matchesFolderEntry(replacement) else { return }
        stopWatchingFile()
        cancelAutosave()
        approvedDiskVersion = nil
        requiresConflictReview = false
        copyFileReference = nil
        fileIdentity = nil
        self.fileURL = nil
        // A detached draft has no disk version to compare or reload. Its
        // next Save must offer a destination, including after a deferred conflict.
        hasExternalConflict = false
        externalConflictRequest = nil
        pendingExternalReload = nil
        pendingConflictReload = nil
        remoteImageFileReference = nil
        resetRemoteImageChoices()
        lastKnownFingerprint = nil
        diskFileFormat = nil
        backingFileMissing = false
        updateHistoryIdentity(nil)
        replaceRemoteResourceContext()
        onRemoteImageBackingChanged?()
        renderImmediately()
        persistRecoveryNow()
    }

    func openVerifiedFolderFile(_ opened: FolderIndex.OpenedFile, decoded: MarkdownFileDecoder.DecodedFile?,
                                replacingCleanPreview: Bool = false) throws {
        guard !isClosed, isReusableEmptyDocument || (replacingCleanPreview && !isDirty) else {
            throw FolderIndex.Failure.fileUnavailable
        }
        let historyID = historyIdentity(at: opened.url)
        try opened.validate()
        guard let decoded else {
            showUndecodableFile(opened.url)
            return
        }
        if replacingCleanPreview {
            approvedAttachmentDestinations.removeAll()
            jumpLine = nil
            jumpHeadingID = nil
            jumpFraction = nil
            editorJumpAnchor = nil
            previewJumpAnchor = nil
            editorLineSelection = nil
            editorSession.revealSelectionOnNextHost = false
        }
        installLoadedFile(decoded, url: opened.url, data: opened.data, fingerprint: opened.fingerprint,
                          identity: DocumentFileIdentity(folderReference: opened.fileReference),
                          reference: opened.fileReference, historyID: historyID)
        if replacingCleanPreview, let textView = editorSession.textView {
            let start = NSRange(location: 0, length: 0)
            textView.setSelectedRange(start)
            textView.scrollRangeToVisible(start)
        }
    }

    /// Consume validated bytes without another path read. The pinned identity
    /// remains authoritative across the UI handoff and subsequent copy saves.
    func openVerifiedCopy(_ opened: DocumentCopyOpenData, decoded: MarkdownFileDecoder.DecodedFile) throws {
        let receipt = opened.receipt
        guard isReusableEmptyDocument, !isClosed else { throw DocumentCopyOpenError.invalidData }
        let historyID = historyIdentity(at: receipt.destinationURL)
        try DocumentCopyReader.validateDirectory(receipt)
        try receipt.fileReference.validate(at: receipt.destinationURL)
        let fingerprint = DocumentFileFingerprint(
            modificationDate: DocumentFileFingerprint.modificationDate(at: receipt.destinationURL),
            contentHash: receipt.contentHash)
        installLoadedFile(decoded, url: receipt.destinationURL, data: opened.data, fingerprint: fingerprint,
                          identity: DocumentFileIdentity(copyReference: receipt.fileReference),
                          reference: receipt.fileReference, historyID: historyID)
    }

    private func installLoadedFile(_ decoded: MarkdownFileDecoder.DecodedFile, url: URL, data: Data,
                                   fingerprint: DocumentFileFingerprint, identity: DocumentFileIdentity,
                                   reference: DocumentCopyFileReference? = nil,
                                   imageReference: DocumentCopyFileReference? = nil, historyID: DocumentHistoryFileID?) {
        clearLinkedSaveCheckpoint()
        approvedDiskVersion = nil
        requiresConflictReview = false
        fileFormat = decoded.format
        diskFileFormat = decoded.format
        copyFileReference = reference
        remoteImageFileReference = reference ?? imageReference
        fileIdentity = identity
        backingFileMissing = false
        setDocumentText(decoded.text, fileURL: url, dirty: false)
        lastKnownFingerprint = fingerprint
        hasExternalConflict = false
        externalConflictRequest = nil
        pendingExternalReload = nil
        pendingConflictReload = nil
        startWatchingFile()
        onRemoteImageBackingChanged?()
        persistRecoveryNow()
        recordHistory(data, reason: .opened, fileID: historyID)
    }

    private func showUndecodableFile(_ url: URL) {
        alert = DocumentAlert(
            message: alertText(.alertUndecodableFile, url.lastPathComponent),
            detail: alertText(.alertUndecodableFileDetail)
        )
    }

    @discardableResult
    private func load(from url: URL) -> Bool {
        do {
            // Read the raw bytes once: the text decodes from them and the
            // fingerprint hashes them, so the stored hash always matches the
            // exact on-disk content (no re-encoding drift).
            let readID = historyIdentity(at: url)
            let (data, imageReference) = try readOrdinaryDocument(at: url)
            let historyID = unchangedHistoryIdentity(readID, at: url)
            guard let decoded = MarkdownFileDecoder.decode(data) else {
                showUndecodableFile(url)
                return false
            }
            installLoadedFile(decoded, url: url, data: data, fingerprint: .of(data: data, at: url),
                              identity: DocumentFileIdentity(url: url),
                              imageReference: imageReference, historyID: historyID)
            let directory = url.deletingLastPathComponent()
            Task.detached(priority: .background) { LegacyPreviewCleaner.clean(in: directory) }
            return true
        } catch {
            alert = DocumentAlert(
                message: alertText(.alertCouldNotOpen, url.lastPathComponent),
                detail: error.localizedDescription
            )
            return false
        }
    }

    /// Folder inheritance requires a pin to the bytes actually read. Ordinary
    /// opens retain their existing fallback for links and larger files.
    private func readOrdinaryDocument(at url: URL) throws -> (Data, DocumentCopyFileReference?) {
        if FolderIndex.isMarkdownExtension(url.pathExtension),
           let reference = try? DocumentCopyFileReference.open(at: url),
           let data = try? reference.read(at: url, maximumCount: FolderIndex.maximumOpenBytes) {
            return (data, reference)
        }
        return (try DocumentFileFingerprint.read(at: url, retainingBytes: true).bytes, nil)
    }

    private struct SaveExpectation {
        let documentID: UUID
        let revision: Int
        let originalFormat: MarkdownFileFormat
        let originalDiskFormat: MarkdownFileFormat?
        let format: MarkdownFileFormat
        let data: Data
        let url: URL
        let writingBackingFile: Bool
        let destination: DocumentSaveDestination
        let approvedHash: Data?
    }

    private struct SaveReceipt {
        let fingerprint: DocumentFileFingerprint
        let ordinaryIdentity: DocumentFileIdentity?
        let reference: DocumentCopyFileReference?
        let historyID: DocumentHistoryFileID?
        let imageReference: DocumentCopyFileReference?
    }

    private func write(to requestedURL: URL, writingBackingFile: Bool, automatically: Bool = false,
                       requiresVacantDestination: Bool = false) -> Bool {
        let folderBacked = fileIdentity?.isFolderFile == true
        let reference = writingBackingFile ? copyFileReference : nil
        let documentID = documentIdentity
        let revision = textMutationRevision
        let originalFormat = fileFormat
        let originalDiskFormat = diskFileFormat
        let consent = writingBackingFile ? approvedDiskVersion : nil
        var url = requestedURL
        do {
            try Task.checkCancellation()
            var destination = try DocumentSaveDestination.capture(at: url, requiresVacant: requiresVacantDestination,
                noFollowAncestors: folderBacked && writingBackingFile)
            let approvedHash: Data?
            switch destination {
            case .existing(let existing):
                try reference?.validate(at: url)
                if folderBacked, existing.entry.type != S_IFREG {
                    throw DocumentFileAccessError.identityChanged
                }
                if !writingBackingFile, copyFileReference?.identity == existing.identity {
                    throw DocumentFileAccessError.identityChanged
                }
                if (reference != nil || folderBacked), existing.linkCount != 1 {
                    throw DocumentFileAccessError.identityChanged
                }
                if let reference, reference.identity != existing.identity {
                    throw DocumentFileAccessError.identityChanged
                }
                let current = try existing.read()
                if writingBackingFile {
                    guard let baseline = lastKnownFingerprint else { throw DocumentFileAccessError.contentChanged }
                    guard current.hash == baseline.contentHash,
                          consent == nil || consent == ExternalConflictComparison.DiskVersion(
                              identity: existing.identity, contentHash: current.hash) else {
                        throw DocumentFileAccessError.contentChanged
                    }
                }
                approvedHash = current.hash
            case .vacant:
                if reference != nil || (writingBackingFile && (folderBacked || !requiresVacantDestination)) {
                    throw DocumentFileAccessError.missing
                }
                approvedHash = nil
            }

            var outputFormat = originalFormat
            var data = outputFormat.encode(text)
            if data == nil {
                if automatically {
                    if encodingConversionRequest == nil, !declinedEncodingConversion {
                        encodingConversionRequest = EncodingConversionRequest(
                            documentID: documentID, bindingGeneration: encodingBindingGeneration,
                            draftGeneration: draftGeneration, revision: revision, originalFormat: originalFormat)
                    }
                    return false
                }
                guard confirmEncodingConversion(originalFormat.encodingLabel) else { return false }
                guard saveIntentIsCurrent(documentID, revision: revision, format: originalFormat) else { return false }
                if writingBackingFile, !requiresVacantDestination {
                    guard let resolved = refreshFileLocation() else { throw DocumentFileAccessError.missing }
                    url = try resolved.get()
                    if url != requestedURL {
                        guard case .existing(let original) = destination else { throw DocumentFileAccessError.missing }
                        let relocated = try DocumentSaveDestination.Existing(at: url, noFollowAncestors: folderBacked)
                        guard original.identity == relocated.identity, original.linkCount == relocated.linkCount,
                              original.entry == relocated.entry || original.entry.type == S_IFLNK,
                              try relocated.read().hash == approvedHash else {
                            throw DocumentFileAccessError.identityChanged
                        }
                        try reference?.validate(at: url)
                        destination = .existing(relocated)
                    }
                }
                outputFormat.encoding = .utf8
                data = outputFormat.encode(text)
            }
            guard let data else { return false }
            let expectation = SaveExpectation(documentID: documentID, revision: revision,
                originalFormat: originalFormat, originalDiskFormat: originalDiskFormat,
                format: outputFormat, data: data, url: url,
                writingBackingFile: writingBackingFile, destination: destination, approvedHash: approvedHash)
            try validateSaveIntent(expectation)
            cancelAutosave()
            let priorHistoryID = writingBackingFile ? historyIdentity(at: url) : nil
            let receipt: SaveReceipt
            if case .existing(let existing) = destination, existing.linkCount > 1 {
                let file = try DocumentLinkedSaveFile(target: existing, writable: true)
                let original = try file.read()
                guard original.hash == approvedHash else { throw DocumentFileAccessError.contentChanged }
                if writingBackingFile, !isDirty, originalFormat == outputFormat, original.data == data {
                    return true
                }
                receipt = try writeLinkedFile(expectation, file: file, original: original)
            } else {
                receipt = try writePreservingMetadata(expectation, reference: reference)
            }
            finishSave(data, at: url, format: outputFormat,
                       references: (receipt.reference, receipt.historyID, receipt.imageReference),
                       folderBacked: folderBacked, priorHistoryID: priorHistoryID,
                       fingerprint: receipt.fingerprint, ordinaryIdentity: receipt.ordinaryIdentity)
            return true
        } catch is CancellationError {
            persistRecoveryNow()
            return false
        } catch {
            if writingBackingFile, !requiresVacantDestination {
                switch error as? DocumentFileAccessError {
                case .contentChanged:
                    if case .failure(let locationError)? = refreshFileLocation() {
                        reportSaveFailure(locationError, at: url, automatically: automatically)
                    } else {
                        raiseExternalConflict()
                    }
                case .missing, .identityChanged:
                    switch refreshFileLocation() {
                    case .success? where reference == nil && !folderBacked:
                        requiresConflictReview = true
                        raiseExternalConflict()
                    default:
                        reportSaveFailure(error, at: url, automatically: automatically)
                    }
                case .publishedUnverified:
                    requiresConflictReview = true
                    isDirty = true
                    raiseExternalConflict()
                    reportSaveFailure(error, at: url, automatically: automatically)
                default:
                    reportSaveFailure(error, at: url, automatically: automatically)
                }
            } else {
                reportSaveFailure(error, at: url, automatically: automatically)
            }
            persistRecoveryNow()
            return false
        }
    }

    private func saveIntentIsCurrent(_ documentID: UUID, revision: Int, format: MarkdownFileFormat) -> Bool {
        !isClosed && !hasExternalConflict
            && documentID == documentIdentity && revision == textMutationRevision && format == fileFormat
            && editorSession.textView?.hasMarkedText() != true
    }

    private func validateSaveIntent(_ expectation: SaveExpectation) throws {
        try Task.checkCancellation()
        guard saveIntentIsCurrent(expectation.documentID, revision: expectation.revision,
                                  format: expectation.originalFormat),
              expectation.originalDiskFormat == diskFileFormat,
              !expectation.writingBackingFile || (fileURL == expectation.url && !requiresConflictReview) else {
            throw CancellationError()
        }
    }

    private func reportSaveFailure(_ error: Error, at url: URL?, automatically: Bool) {
        if error is CancellationError { return }
        let access = error as? DocumentFileAccessError
        if automatically, let access {
            guard autosaveError != access else { return }
            autosaveError = access
        }
        let detail: String
        switch access {
        case .io(let code):
            detail = POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO).localizedDescription
        case .busy:
            detail = POSIXError(.EWOULDBLOCK).localizedDescription
        case .missing, .identityChanged, .contentChanged, .publishedUnverified:
            detail = alertText(.alertUnverifiedSaveDestination)
        case nil:
            if error is LinkedSaveRecoveryRequired {
                if automatically { return }
                detail = alertText(.alertRecoveryRequiredForLinkedSave)
            } else if error is UnverifiedSaveDestination {
                detail = alertText(.alertUnverifiedSaveDestination)
            } else {
                detail = error.localizedDescription
            }
        }
        alert = DocumentAlert(message: alertText(.alertCouldNotSave, url?.lastPathComponent ?? ""), detail: detail)
    }

    private func finishSave(_ data: Data, at url: URL, format: MarkdownFileFormat,
                            references: (DocumentCopyFileReference?, DocumentHistoryFileID?, DocumentCopyFileReference?),
                            folderBacked: Bool, priorHistoryID: DocumentHistoryFileID?,
                            fingerprint: DocumentFileFingerprint? = nil, ordinaryIdentity: DocumentFileIdentity? = nil) {
        let (newCopyReference, savedHistoryID, imageReference) = references
        clearLinkedSaveCheckpoint()
        copyFileReference = newCopyReference
        remoteImageFileReference = newCopyReference ?? imageReference
        lastKnownFingerprint = fingerprint ?? DocumentFileFingerprint.of(data: data, at: url)
        approvedDiskVersion = nil
        requiresConflictReview = false
        autosaveError = nil
        fileURL = url
        fileIdentity = newCopyReference.map {
            folderBacked ? DocumentFileIdentity(folderReference: $0) : DocumentFileIdentity(copyReference: $0)
        } ?? ordinaryIdentity ?? DocumentFileIdentity(url: url)
        fileFormat = format
        diskFileFormat = format
        isDirty = false
        backingFileMissing = false
        beginDraftGeneration()
        hasExternalConflict = false
        externalConflictRequest = nil
        startWatchingFile()
        onRemoteImageBackingChanged?()
        persistRecoveryNow()
        recordHistory(data, reason: .saved, fileID: savedHistoryID, replacing: priorHistoryID)
    }

    private struct LinkedSaveRecoveryRequired: Error {}

    private func writeLinkedFile(_ expectation: SaveExpectation, file: DocumentLinkedSaveFile,
                                 original: DocumentLinkedSaveFile.Contents) throws -> SaveReceipt {
        let data = expectation.data
        let url = expectation.url
        let baseline = DocumentFileFingerprint(modificationDate: DocumentFileFingerprint.modificationDate(at: url),
                                               contentHash: original.hash)
        var checkpoint = DocumentRecoverySnapshot(id: recoveryID, text: text, fileURL: url,
            identity: DocumentFileIdentity(url: url), format: expectation.format, fingerprint: baseline, isDirty: true,
            windowFrame: windowFrame)
        let targetHash = DocumentFileFingerprint.hash(of: data)
        checkpoint.linkedSave = DocumentLinkedSaveIntent(fileKey: file.historyID?.storageKey, targetHash: targetHash)
        // Keep a complete draft before risking any bytes in the shared inode.
        guard recoveryRepository != nil else { throw LinkedSaveRecoveryRequired() }
        linkedSaveCheckpoint = checkpoint
        guard persistRecoveryNow() else {
            clearLinkedSaveCheckpoint()
            throw LinkedSaveRecoveryRequired()
        }
        do {
            try linkedSaveDidCheckpoint()
            let confirmed = try file.read()
            guard confirmed.hash == original.hash else { throw DocumentFileAccessError.contentChanged }
            try validateSaveIntent(expectation)
            try file.validate(matching: confirmed, requiresHardLinks: true)
        } catch {
            clearLinkedSaveCheckpoint()
            throw error
        }

        do {
            try linkedSaveWrite(data, file.handle, nil)
        } catch {
            if let current = try? file.read(checkCancellation: false) {
                if current.data == original.data {
                    clearLinkedSaveCheckpoint()
                } else if data.starts(with: current.data),
                          (try? file.validate(matching: current, requiresHardLinks: true)) != nil,
                          (try? linkedSaveWrite(original.data, file.handle, nil)) != nil,
                          (try? file.read(checkCancellation: false).data) == original.data {
                    clearLinkedSaveCheckpoint()
                }
            }
            if linkedSaveCheckpoint != nil {
                // Once truncation starts, the recovery choice belongs to this inode.
                fileURL = url
                fileIdentity = checkpoint.identity
                lastKnownFingerprint = baseline
                isDirty = true
                hasExternalConflict = true
                if let observed = try? file.read(checkCancellation: false),
                   observed.data.count < data.count, data.starts(with: observed.data), file.historyID != nil {
                    linkedSaveRepairHash = observed.hash
                }
                startWatchingFile()
            }
            throw error
        }
        guard let published = try? file.read(checkCancellation: false), published.hash == targetHash,
              (try? file.validate(matching: published, requiresHardLinks: true)) != nil else {
            throw DocumentFileAccessError.publishedUnverified
        }
        return SaveReceipt(fingerprint: DocumentFileFingerprint(
            modificationDate: DocumentFileFingerprint.modificationDate(at: url), contentHash: published.hash),
            ordinaryIdentity: file.pinnedIdentity, reference: nil, historyID: file.historyID, imageReference: nil)
    }

    private func clearLinkedSaveCheckpoint() {
        linkedSaveCheckpoint = nil
        linkedSaveRepairHash = nil
    }

    private struct UnverifiedSaveDestination: Error {}

    private func writePreservingMetadata(_ expectation: SaveExpectation,
                                         reference: DocumentCopyFileReference?) throws -> SaveReceipt {
        let url = expectation.url
        let manager = FileManager.default
        let replacement = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                          appropriateFor: url, create: true)
        defer { try? manager.removeItem(at: replacement) }
        let temporary = replacement.appendingPathComponent(UUID().uuidString)
        try copySaveIO.writeTemporary(expectation.data, temporary)
        let staging = try DocumentCopyFileReference.open(at: temporary)
        let outputHash = DocumentFileFingerprint.hash(of: expectation.data)
        let staged = try staging.stableRead(at: temporary, retainingBytes: false,
                                          expectedCount: expectation.data.count)
        guard staged.hash == outputHash else { throw DocumentFileAccessError.contentChanged }

        func verifyStaging() throws {
            try staging.validate(at: temporary)
            let current = try DocumentStableRead.pathInfo(temporary, followingSymlink: false)
            guard staged.stamp == DocumentFileStamp(current) else { throw DocumentFileAccessError.contentChanged }
        }

        func verifiedReceipt() throws -> SaveReceipt {
            let published: DocumentStableRead
            do {
                switch expectation.destination {
                case .existing(let file): try file.parent.validate()
                case .vacant(let parent): try parent.validate()
                }
                published = try staging.stableRead(at: url, retainingBytes: false,
                    expectedCount: expectation.data.count, checkCancellation: false)
                guard published.hash == outputHash else { throw DocumentFileAccessError.publishedUnverified }
            } catch {
                throw DocumentFileAccessError.publishedUnverified
            }
            let history = historyIdentity(at: url)
            let info = try? DocumentStableRead.pathInfo(url, followingSymlink: false)
            let verifiedHistory = history.flatMap { identity in
                info.flatMap { identity.matches($0) && DocumentFileStamp($0) == published.stamp ? identity : nil }
            }
            let imageReference = FolderIndex.isMarkdownExtension(url.pathExtension)
                && expectation.data.count <= FolderIndex.maximumOpenBytes ? staging : nil
            let ordinaryIdentity: DocumentFileIdentity?
            do {
                ordinaryIdentity = reference == nil ? DocumentFileIdentity(url: url, liveHandle: try staging.duplicateHandle()) : nil
            } catch {
                throw DocumentFileAccessError.publishedUnverified
            }
            return SaveReceipt(fingerprint: published.fingerprint, ordinaryIdentity: ordinaryIdentity,
                               reference: reference == nil ? nil : staging,
                               historyID: verifiedHistory, imageReference: imageReference)
        }

        switch expectation.destination {
        case .existing(let file):
            let lock = try file.openForLock()
            while flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) != 0 {
                let code = errno
                if code == EINTR { continue }
                if code == ENOTSUP || code == EOPNOTSUPP {
                    try validateSaveIntent(expectation)
                    return try publishCoordinated(expectation, file: file, temporary: temporary, staging: staging,
                                                  staged: staged, outputHash: outputHash, retainReference: reference != nil)
                }
                throw DocumentFileAccessError.system(code)
            }
            defer { flock(lock.fileDescriptor, LOCK_UN) }
            let final = try file.read(descriptor: lock.fileDescriptor)
            guard final.hash == expectation.approvedHash else { throw DocumentFileAccessError.contentChanged }
            try reference?.validate(at: url)
            try verifyStaging()
            try validateSaveIntent(expectation)
            try file.validate(descriptor: lock.fileDescriptor, matching: final.stamp)
            try copySaveIO.replace(url, temporary)
            return try verifiedReceipt()
        case .vacant(let parent):
            try verifyStaging()
            try validateSaveIntent(expectation)
            try parent.validate()
            guard renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) == 0 else {
                let code = errno
                if code == EEXIST { throw DocumentFileAccessError.identityChanged }
                throw DocumentFileAccessError.system(code)
            }
            return try verifiedReceipt()
        }
    }

    private func publishCoordinated(_ expectation: SaveExpectation, file: DocumentSaveDestination.Existing,
                                    temporary: URL, staging: DocumentCopyFileReference, staged: DocumentStableRead,
                                    outputHash: Data, retainReference: Bool) throws -> SaveReceipt {
        let url = expectation.url
        let count = expectation.data.count
        let approvedHash = expectation.approvedHash
        let captureHistory = historyRepository != nil
        let imageReference = FolderIndex.isMarkdownExtension(url.pathExtension)
            && count <= FolderIndex.maximumOpenBytes ? staging : nil
        var coordinationError: NSError?
        var result: Result<SaveReceipt, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forReplacing,
                                                         error: &coordinationError) { coordinatedURL in
            result = Result {
                guard coordinatedURL == url else { throw DocumentFileAccessError.identityChanged }
                let final = try file.read()
                guard final.hash == approvedHash else { throw DocumentFileAccessError.contentChanged }
                try staging.validate(at: temporary)
                let current = try DocumentStableRead.pathInfo(temporary, followingSymlink: false)
                guard staged.stamp == DocumentFileStamp(current) else { throw DocumentFileAccessError.contentChanged }
                try Task.checkCancellation()
                try file.validate(matching: final.stamp)
                _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary, backupItemName: nil, options: [])
                do {
                    try file.parent.validate()
                    let published = try staging.stableRead(at: url, retainingBytes: false,
                                                          expectedCount: count, checkCancellation: false)
                    guard published.hash == outputHash else { throw DocumentFileAccessError.publishedUnverified }
                    let info = try DocumentStableRead.pathInfo(url, followingSymlink: false)
                    let history = captureHistory ? DocumentHistoryFileID(url: url) : nil
                    let matchedHistory = history.flatMap {
                        $0.matches(info) && DocumentCopyFileIdentity(info) == published.stamp.identity ? $0 : nil
                    }
                    let ordinaryIdentity = retainReference ? nil : DocumentFileIdentity(url: url, liveHandle: try staging.duplicateHandle())
                    return SaveReceipt(fingerprint: published.fingerprint, ordinaryIdentity: ordinaryIdentity,
                        reference: retainReference ? staging : nil, historyID: matchedHistory,
                        imageReference: imageReference)
                } catch {
                    throw DocumentFileAccessError.publishedUnverified
                }
            }
        }
        if let result { return try result.get() }
        throw (coordinationError as Error?) ?? DocumentFileAccessError.io(EIO)
    }

    func resolveEncodingConversion(requestID: UUID, convertToUTF8: Bool) {
        guard let request = encodingConversionRequest, request.id == requestID, !isClosed, isDirty,
              request.documentID == documentIdentity, request.bindingGeneration == encodingBindingGeneration,
              request.draftGeneration == draftGeneration, request.revision == textMutationRevision,
              request.originalFormat == fileFormat else { return }
        encodingConversionRequest = nil
        if convertToUTF8 {
            approveDraftEncodingConversion()
            autosaveNow()
        } else {
            declinedEncodingConversion = true
        }
    }

    /// An explicit conversion of the recovery draft does not require a timer's sheet.
    func convertRecoveredDraftToUTF8() {
        guard !isClosed, isDirty, recoveredDraftGeneration == draftGeneration,
              fileFormat.encoding != .utf8 else { return }
        encodingConversionRequest = nil
        approveDraftEncodingConversion()
        if !hasExternalConflict { _ = save() }
    }

    private func approveDraftEncodingConversion() {
        // The sheet approves the draft's encoding. Existing disk bytes and
        // their format are still the old version until a write is verified.
        fileFormat.encoding = .utf8
        declinedEncodingConversion = false
        persistRecoveryNow()
    }

    private func invalidateEncodingBinding() {
        encodingBindingGeneration &+= 1
        if encodingConversionRequest != nil { encodingConversionRequest = nil }
        declinedEncodingConversion = false
    }

    private func beginDraftGeneration() {
        draftGeneration &+= 1
        recoveredDraftGeneration = nil
        invalidateEncodingBinding()
    }

    private func setDocumentText(_ newText: String, fileURL newFileURL: URL?, dirty: Bool) {
        beginDraftGeneration()
        resetRemoteImageChoices()
        replaceRemoteResourceContext()
        headingNavigationTask?.cancel()
        headingNavigationTask = nil
        cancelAutosave()
        stopWatchingFile()
        approvedDiskVersion = nil
        requiresConflictReview = false
        autosaveError = nil
        isLoading = true
        text = newText
        // Another document's history does not apply to this one.
        editorSession.resetText(to: newText)
        fileURL = newFileURL
        isDirty = dirty
        renderImmediately()
        documentIdentity = UUID()
        isLoading = false
    }

    /// Keep one active parse and one pending revision, without retaining a
    /// document snapshot for every keystroke while the worker is busy.
    private func scheduleRender(delay: Duration? = nil) {
        guard !isClosed else { return }
        renderGeneration &+= 1
        let generation = renderGeneration
        hasPendingRender = true
        renderDebounceTask?.cancel()
        let delay = delay ?? renderDebounce
        isDebouncingRender = delay > .zero
        renderDebounceTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled, let self, self.renderGeneration == generation else { return }
            self.isDebouncingRender = false
            self.startRenderIfNeeded()
        }
    }

    private func startRenderIfNeeded() {
        guard !isClosed, renderTask == nil, hasPendingRender else { return }
        refreshInheritedRemoteImages()
        let contextToken = remoteResourceContextToken
        let generation = renderGeneration
        let revision = sourceLineRevision
        let mutationRevision = textMutationRevision
        let snapshot = makeRenderSnapshot()
        let worker = renderWorker
        renderTask = Task { [weak self] in
            let (result, report) = await worker.renderForPreview(snapshot)
            guard let self else { return }
            self.refreshInheritedRemoteImages()
            self.renderTask = nil
            if self.renderGeneration == generation, self.resourceContextIsCurrent(contextToken) {
                self.renderedSourceLineRevision = revision
                self.renderedTextMutationRevision = mutationRevision
                self.renderedEditableFormulaLines = Set(result.displayFormulaEdits.keys)
                // A permission change rebuilds the same body. Retain its
                // runtime evidence so the status control can revoke the grant.
                if self.previewDetectedRemoteImage, self.rendered.body != result.body {
                    self.previewDetectedRemoteImage = false
                }
                self.remoteResourceReport = report
                self.rendered = result
                self.renderedRemoteResourceContextToken = contextToken
                self.hasPendingRender = false
            } else if !self.isDebouncingRender {
                self.startRenderIfNeeded()
            }
        }
    }

    func renderImmediately() { scheduleRender(delay: .zero) }

    func reRenderForSettingsChange() { renderImmediately() }

    private func makeRenderSnapshot(text source: String? = nil) -> DocumentRenderSnapshot {
        let preferences = renderConfigProvider()
        let syntax = syntaxConfigProvider()
        return DocumentRenderSnapshot(text: source ?? text, baseURL: baseURL,
            citationStyle: preferences.citationStyle, numberAllEquations: preferences.numberAllEquations,
            inlineFeatures: syntax.0, alertLanguage: syntax.1,
            remoteResourcePolicy: remoteResourcePolicy,
            offlineHTMLLabels: OfflineHTMLLabels(remoteImageBlocked: alertText(.offlineHTMLRemoteImageBlocked),
                                                 localImageUnavailable: alertText(.offlineHTMLLocalImageUnavailable)))
    }

    /// Await the latest generation without blocking the main actor. If an edit
    /// arrives during the wait, continue until that newer generation is published.
    func flushPendingRender() async {
        if isDebouncingRender { renderImmediately() }
        while hasPendingRender {
            if let renderTask { await renderTask.value }
            else { await renderDebounceTask?.value }
        }
    }

    // MARK: External file changes

    struct WatchedVersion: Sendable {
        let fingerprint: DocumentFileFingerprint
        let identity: DocumentCopyFileIdentity
    }

    /// In-memory inputs for driving the external-change state machine without
    /// filesystem access or waiting on timers. Normal stores use the file APIs.
    @MainActor
    struct ExternalChangeIO {
        let resolveLocation: (URL) throws -> URL
        let observe: (URL, @escaping @MainActor (Result<WatchedVersion, Error>) -> Void) -> Void
        let readReload: (URL) throws -> (ExternalConflictComparison.DiskVersion, Data)
        let makeIdentity: (URL) -> DocumentFileIdentity
        let modificationDate: (URL) -> Date?
        let scheduleAutosave: (TimeInterval, @escaping @MainActor () -> Void) -> Task<Void, Never>
        let attemptAutosave: () -> Void
    }

    func installInMemoryBacking(at url: URL, data: Data, fingerprint: DocumentFileFingerprint) {
        guard !isClosed, let externalChangeIO, let decoded = MarkdownFileDecoder.decode(data) else { return }
        installLoadedFile(decoded, url: url, data: data, fingerprint: fingerprint,
                          identity: externalChangeIO.makeIdentity(url), historyID: nil)
    }

    /// Re-arm the same watcher while invalidating callbacks from its old binding.
    private func startWatchingFile() {
        guard !isClosed else { return }
        guard let fileURL, !(backingFileMissing && fileIdentity?.isFolderFile == true) else {
            stopWatchingFile()
            return
        }
        watcherGeneration &+= 1
        let generation = watcherGeneration
        let watcher = fileWatcher ?? fileWatcherFactory()
        watcher.onEvent = { [weak self] in
            guard let self, watcherGeneration == generation else { return }
            evaluateExternalChange()
        }
        fileWatcher = watcher
        watcher.watch(url: fileURL)
    }

    /// Detaches the watcher (window close). Idempotent.
    func stopWatchingFile() {
        watcherGeneration &+= 1
        fileWatcher?.onEvent = nil
        fileWatcher?.stop()
    }

    private func evaluateExternalChange() {
        guard case .success(let url)? = refreshFileLocation(), !isLoading, !isClosed, !hasExternalConflict else { return }
        let lastKnown = lastKnownFingerprint
        let reference = copyFileReference
        let documentID = documentIdentity
        let generation = watcherGeneration
        watcherObservation &+= 1
        let observation = watcherObservation
        let complete: @MainActor (Result<WatchedVersion, Error>) -> Void = { [weak self] result in
            guard let self, self.watcherGeneration == generation, self.watcherObservation == observation,
                  self.documentIdentity == documentID, self.fileURL == url, self.lastKnownFingerprint == lastKnown,
                  self.copyFileReference === reference, !self.isClosed, !self.hasExternalConflict,
                  !self.backingFileMissing else { return }
            self.watcherObservation &+= 1
            self.applyExternalChange(result, lastKnown: lastKnown, url: url)
        }
        if let externalChangeIO {
            externalChangeIO.observe(url, complete)
            return
        }
        Task.detached(priority: .utility) {
            let result = Result {
                let read = try DocumentFileFingerprint.read(at: url, reference: reference)
                return WatchedVersion(fingerprint: read.fingerprint, identity: read.stamp.identity)
            }
            await complete(result)
        }
    }

    private func applyExternalChange(_ observation: Result<WatchedVersion, Error>,
                                     lastKnown: DocumentFileFingerprint?, url: URL) {
        let current: WatchedVersion
        switch observation {
        case .success(let version):
            current = version
        case .failure(let error):
            switch error as? DocumentFileAccessError {
            case .missing, .identityChanged: refreshFileLocation()
            case .contentChanged:
                if isDirty || approvedDiskVersion != nil { raiseExternalConflict() }
                else { beginExternalReload() }
            default: break
            }
            return
        }
        if let approvedDiskVersion,
           approvedDiskVersion != .init(identity: current.identity, contentHash: current.fingerprint.contentHash) {
            requiresConflictReview = true
            raiseExternalConflict()
            return
        }
        if requiresConflictReview || current.fingerprint.contentHash != lastKnown?.contentHash {
            if isDirty { raiseExternalConflict() }
            else { beginExternalReload() }
            return
        }
        lastKnownFingerprint = current.fingerprint
        if copyFileReference == nil { fileIdentity = externalFileIdentity(at: url) }
        autosaveError = nil
        updateHistoryIdentity(historyIdentity(at: url))
    }

    /// Starts the viewport-preserving reload handshake: `ContentView` observes
    /// `pendingExternalReload`, captures the active surface's live anchor, and
    /// calls `completeExternalReload(anchor:)`.
    private func beginExternalReload() {
        guard !isClosed, !backingFileMissing, pendingExternalReload == nil else { return }
        stopConversion(sourceChanged: true)
        pendingExternalReload = UUID()
    }

    /// Replaces the document content with the current on-disk content, keeping
    /// `documentIdentity` (so mode, outline visibility, and find state stay)
    /// and landing both surfaces on `anchor`. An edit that slipped in between
    /// the reload request and this completion downgrades to the conflict
    /// prompt rather than clobbering it.
    func completeExternalReload(anchor: ViewportAnchor?) {
        guard let pendingExternalReload else { return }
        completeExternalReload(requestID: pendingExternalReload, anchor: anchor)
    }

    func completeExternalReload(requestID: UUID, anchor: ViewportAnchor?) {
        guard !isClosed, pendingExternalReload == requestID else { return }
        let compared = pendingConflictReload
        clearPendingExternalReload()
        guard !hasExternalConflict || compared != nil else { return }
        refreshFileLocation()
        guard let fileURL else { return }

        if let compared, !matchesComparedEditor(compared) {
            raiseExternalConflict()
            return
        }
        let readID = historyIdentity(at: fileURL)
        let loaded: (Data, DocumentCopyFileReference?)?
        if backingFileMissing {
            loaded = nil
        } else if let compared {
            // The disk can change again while ContentView captures its viewport.
            // Validate identity and bytes before touching the editor or its Undo history.
            let reference = copyFileReference ?? (externalChangeIO == nil && FolderIndex.isMarkdownExtension(fileURL.pathExtension)
                ? try? DocumentCopyFileReference.open(at: fileURL) : nil)
            let diskRead = if let externalChangeIO {
                try? externalChangeIO.readReload(fileURL)
            } else {
                try? ExternalConflictComparison.DiskVersion.read(at: fileURL, reference: reference)
            }
            guard let (version, bytes) = diskRead, version == compared.disk else {
                raiseExternalConflict()
                return
            }
            loaded = (bytes, bytes.count <= FolderIndex.maximumOpenBytes ? reference : copyFileReference)
        } else if let externalChangeIO {
            loaded = (try? externalChangeIO.readReload(fileURL)).map { ($0.1, nil) }
        } else if let copyFileReference {
            loaded = (try? copyFileReference.read(at: fileURL)).map { ($0, copyFileReference) }
        } else {
            loaded = try? readOrdinaryDocument(at: fileURL)
        }
        guard let (data, imageReference) = loaded, let decoded = compared?.decoded ?? MarkdownFileDecoder.decode(data) else {
            if compared != nil { raiseExternalConflict() }
            alert = DocumentAlert(
                message: alertText(.alertCouldNotOpen, fileURL.lastPathComponent),
                detail: alertText(.alertExternalReloadFailedDetail)
            )
            return
        }
        let historyID = unchangedHistoryIdentity(readID, at: fileURL)
        guard !isDirty || compared != nil else {
            raiseExternalConflict()
            return
        }

        // The input method can own a provisional buffer while the document is
        // still clean. Do not accept the disk text/fingerprint unless the kept
        // editor can accept it too; its later commit would otherwise resurrect
        // the old document and silently autosave over the external version.
        // A successful reset also clears undo actions against the replaced text.
        guard editorSession.resetText(to: decoded.text) else {
            raiseExternalConflict()
            return
        }

        resetRemoteImageChoices()
        replaceRemoteResourceContext(keepingConversionNotice: true)
        remoteImageFileReference = imageReference
        cancelAutosave()
        jumpLine = nil
        jumpHeadingID = nil
        jumpFraction = nil
        if let anchor {
            editorJumpAnchor = anchor
            previewJumpAnchor = anchor
        }
        clearLinkedSaveCheckpoint()
        approvedDiskVersion = nil
        requiresConflictReview = false
        fileFormat = decoded.format
        diskFileFormat = decoded.format
        if copyFileReference == nil { fileIdentity = externalFileIdentity(at: fileURL) }
        backingFileMissing = false
        beginDraftGeneration()
        isLoading = true
        text = decoded.text
        isDirty = false
        renderImmediately()
        isLoading = false
        lastKnownFingerprint = DocumentFileFingerprint(modificationDate: externalModificationDate(at: fileURL),
                                                      contentHash: DocumentFileFingerprint.hash(of: data))
        hasExternalConflict = false
        externalConflictRequest = nil
        startWatchingFile()
        onRemoteImageBackingChanged?()
        persistRecoveryNow()
        recordHistory(data, reason: .externalReload, fileID: historyID)
    }

    private func clearPendingExternalReload() {
        pendingConflictReload = nil
        if pendingExternalReload != nil { pendingExternalReload = nil }
    }

    /// Enters the conflict state: writes stop, autosave is suspended, and the
    /// window layer is asked to present the choice. Re-raising while the
    /// prompt is already pending keeps a single prompt.
    private func raiseExternalConflict() {
        stopConversion(sourceChanged: true)
        if approvedDiskVersion != nil { requiresConflictReview = true }
        approvedDiskVersion = nil
        hasExternalConflict = true
        cancelAutosave()
        persistRecoveryNow()
        guard externalConflictRequest == nil else { return }
        externalConflictRequest = ExternalConflictRequest()
    }

    /// Snapshot the editor without modifying its Undo/recovery state. Reading
    /// and decoding the other version happens off the main actor.
    func externalConflictComparison() async -> ExternalConflictComparison? {
        refreshFileLocation()
        guard hasExternalConflict, !isClosed, !offersLinkedSaveRepair, !backingFileMissing,
              let request = externalConflictRequest, let url = fileURL else { return nil }
        let revision = textMutationRevision, documentID = documentIdentity
        let editorText = text, editorFormat = fileFormat, reference = copyFileReference
        let task = Task.detached(priority: .userInitiated) { () throws -> ExternalConflictComparison in
            let (disk, bytes) = try ExternalConflictComparison.DiskVersion.read(at: url, reference: reference)
            try Task.checkCancellation()
            return ExternalConflictComparison(request: request, documentID: documentID, editorRevision: revision,
                editorText: editorText, editorFormat: editorFormat, url: url, disk: disk, decoded: MarkdownFileDecoder.decode(bytes))
        }
        let comparison = await withTaskCancellationHandler { try? await task.value } onCancel: { task.cancel() }
        guard !Task.isCancelled, let comparison, isCurrentConflict(comparison) else { return nil }
        return comparison
    }

    private func isCurrentConflict(_ comparison: ExternalConflictComparison) -> Bool {
        !isClosed && hasExternalConflict && !offersLinkedSaveRepair && !backingFileMissing
            && externalConflictRequest == comparison.request && matchesComparedEditor(comparison)
    }

    private func matchesComparedEditor(_ comparison: ExternalConflictComparison) -> Bool {
        documentIdentity == comparison.documentID && fileURL == comparison.url
            && textMutationRevision == comparison.editorRevision && fileFormat == comparison.editorFormat
    }

    private var isExternalConflictDeferred: Bool {
        !isClosed && hasExternalConflict && externalConflictRequest == nil && pendingConflictReload == nil
    }

    var canReviewExternalConflict: Bool {
        isExternalConflictDeferred && fileURL != nil && !backingFileMissing
    }

    func reviewExternalConflict() {
        guard !isClosed, hasExternalConflict else { return }
        if linkedSaveRepairHash != nil, linkedSaveCheckpoint?.text != text {
            linkedSaveRepairHash = nil
        }
        guard isExternalConflictDeferred else { return }
        refreshFileLocation()
        guard !backingFileMissing || offersLinkedSaveRepair else { return }
        externalConflictRequest = ExternalConflictRequest()
    }

    /// Later, Esc, and saving a copy leave the original suspended.
    func deferExternalConflict() {
        guard hasExternalConflict, !offersLinkedSaveRepair, pendingConflictReload == nil else { return }
        externalConflictRequest = nil
        refreshFileLocation()
        if backingFileMissing { hasExternalConflict = false }
    }

    @discardableResult
    func resolveExternalConflict(_ comparison: ExternalConflictComparison, reloadingFromDisk: Bool) async -> Bool {
        refreshFileLocation()
        guard !reloadingFromDisk || comparison.decoded != nil, isCurrentConflict(comparison) else { return false }
        let url = comparison.url, reference = copyFileReference
        let task = Task.detached(priority: .userInitiated) {
            try ExternalConflictComparison.DiskVersion.read(at: url, reference: reference).0
        }
        let disk = await withTaskCancellationHandler { try? await task.value } onCancel: { task.cancel() }
        refreshFileLocation()
        guard !Task.isCancelled, disk == comparison.disk else { return false }
        return applyExternalConflictDecision(comparison, reloadingFromDisk: reloadingFromDisk)
    }

    func resolveInMemoryConflict(reloadingFromDisk: Bool) throws -> Bool {
        guard let externalChangeIO, let request = externalConflictRequest, let url = fileURL else { return false }
        let (disk, bytes) = try externalChangeIO.readReload(url)
        let comparison = ExternalConflictComparison(request: request, documentID: documentIdentity,
            editorRevision: textMutationRevision, editorText: text, editorFormat: fileFormat,
            url: url, disk: disk, decoded: MarkdownFileDecoder.decode(bytes))
        return applyExternalConflictDecision(comparison, reloadingFromDisk: reloadingFromDisk)
    }

    private func applyExternalConflictDecision(_ comparison: ExternalConflictComparison, reloadingFromDisk: Bool) -> Bool {
        guard !reloadingFromDisk || comparison.decoded != nil, isCurrentConflict(comparison),
              editorSession.textView?.hasMarkedText() != true else { return false }

        externalConflictRequest = nil
        if reloadingFromDisk {
            pendingConflictReload = comparison
            beginExternalReload()
        } else {
            // A clean reload may still be waiting for its viewport anchor.
            clearPendingExternalReload()
            clearLinkedSaveCheckpoint()
            lastKnownFingerprint = DocumentFileFingerprint(modificationDate: externalModificationDate(at: comparison.url),
                                                          contentHash: comparison.disk.contentHash)
            diskFileFormat = comparison.decoded?.format
            approvedDiskVersion = comparison.disk
            requiresConflictReview = false
            if copyFileReference == nil { fileIdentity = externalFileIdentity(at: comparison.url) }
            // The retained editor version needs saving even without a local edit.
            if !isDirty { isDirty = true }
            hasExternalConflict = false
            scheduleAutosaveIfNeeded()
            persistRecoveryNow()
        }
        return true
    }

    private func cancelAutosave() {
        autosaveEpoch &+= 1
        autosaveTask?.cancel()
        autosaveTask = nil
        autosaveIdleID = nil
        autosaveDeadlineTask?.cancel()
        autosaveDeadlineTask = nil
        autosaveDeadlineID = nil
        autosaveExecution?.cancel()
        autosaveExecution = nil
        autosaveExecutionID = nil
    }

    private func scheduleAutosaveIfNeeded() {
        guard !isClosed, fileURL != nil, !hasExternalConflict, !backingFileMissing,
              !requiresConflictReview else {
            cancelAutosave()
            return
        }
        guard autosaveExecutionID == nil, !isSaving else { return }
        let epoch = autosaveEpoch
        let documentID = documentIdentity
        autosaveTask?.cancel()
        let idle = UUID()
        autosaveIdleID = idle
        autosaveTask = delayedAutosave(after: autosaveDelay) {
            $0.autosaveTimerFired(epoch: epoch, documentID: documentID, id: idle, isDeadline: false)
        }
        // Starts at the first unsaved edit, never postponed by more typing.
        if autosaveDeadlineTask == nil {
            let deadline = UUID()
            autosaveDeadlineID = deadline
            autosaveDeadlineTask = delayedAutosave(after: maximumAutosaveDelay) {
                $0.autosaveTimerFired(epoch: epoch, documentID: documentID, id: deadline, isDeadline: true)
            }
        }
    }

    private func autosaveTimerFired(epoch: Int, documentID: UUID, id: UUID, isDeadline: Bool) {
        guard epoch == autosaveEpoch, documentID == documentIdentity, !isClosed,
              (isDeadline ? autosaveDeadlineID : autosaveIdleID) == id, autosaveExecutionID == nil else { return }
        if isDeadline {
            autosaveDeadlineTask = nil
            autosaveTask?.cancel()
            autosaveTask = nil
        } else {
            autosaveTask = nil
            autosaveDeadlineTask?.cancel()
            autosaveDeadlineTask = nil
        }
        autosaveIdleID = nil
        autosaveDeadlineID = nil
        let execution = UUID()
        autosaveExecutionID = execution
        autosaveExecution = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, !isClosed, epoch == autosaveEpoch,
                  documentID == documentIdentity, autosaveExecutionID == execution else { return }
            autosaveExecution = nil
            autosaveExecutionID = nil
            autosaveNow()
        }
    }

    private func delayedTask(after seconds: TimeInterval, action: @escaping @MainActor (DocumentStore) -> Void) -> Task<Void, Never> {
        Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard !Task.isCancelled, let self, !self.isClosed else { return }
            action(self)
        }
    }

    private func delayedAutosave(after seconds: TimeInterval,
                                 action: @escaping @MainActor (DocumentStore) -> Void) -> Task<Void, Never> {
        guard let externalChangeIO else { return delayedTask(after: seconds, action: action) }
        return externalChangeIO.scheduleAutosave(seconds) { [weak self] in
            if let self { action(self) }
        }
    }

    private func autosaveNow() {
        guard isDirty, !hasExternalConflict, !backingFileMissing, !requiresConflictReview else { return }
        if let externalChangeIO {
            externalChangeIO.attemptAutosave()
        } else {
            _ = performSave(automatically: true)
        }
    }

    /// Resolve a move before touching the original path. A failed read or
    /// permission check does not establish deletion.
    @discardableResult
    func refreshFileLocation() -> Result<URL, Error>? {
        guard let previous = fileURL, !isClosed else { return nil }
        let resolved: URL
        do {
            try Task.checkCancellation()
            if let externalChangeIO {
                resolved = try externalChangeIO.resolveLocation(previous)
            } else {
                resolved = try verifiedExternalLocation(from: previous)
            }
        } catch {
            switch error as? DocumentFileAccessError {
            case .missing:
                markBackingFileMissing()
            case .identityChanged where copyFileReference != nil || fileIdentity?.isFolderFile == true:
                markBackingFileMissing()
            default:
                break
            }
            return .failure(error)
        }
        let previouslyMissing = backingFileMissing
        backingFileMissing = false
        if resolved != previous {
            let wasAwaitingEncoding = encodingConversionRequest != nil
            fileURL = resolved
            if copyFileReference == nil { fileIdentity = externalFileIdentity(at: resolved) }
            startWatchingFile()
            renderImmediately()
            persistRecoveryNow()
            if wasAwaitingEncoding { scheduleAutosaveIfNeeded() }
        }
        if previouslyMissing || resolved != previous { onRemoteImageBackingChanged?() }
        return .success(resolved)
    }

    private func verifiedExternalLocation(from previous: URL) throws -> URL {
        guard let identity = fileIdentity else { throw DocumentFileAccessError.identityChanged }
        let resolved = try identity.resolveVerified(fallback: previous)
        if identity.isFolderFile, copyFileReference == nil {
            let reference = try identity.verifiedFolderFile(at: resolved)
            copyFileReference = reference
            fileIdentity = DocumentFileIdentity(folderReference: reference)
            backingFileMissing = false
            startWatchingFile()
        } else if let copyFileReference {
            try copyFileReference.validate(at: resolved)
        }
        _ = try DocumentSaveDestination.Existing(at: resolved, noFollowAncestors: identity.isFolderFile)
        return resolved
    }

    private func externalFileIdentity(at url: URL) -> DocumentFileIdentity {
        if let externalChangeIO { return externalChangeIO.makeIdentity(url) }
        return DocumentFileIdentity(url: url)
    }

    private func externalModificationDate(at url: URL) -> Date? {
        if let externalChangeIO { return externalChangeIO.modificationDate(url) }
        return DocumentFileFingerprint.modificationDate(at: url)
    }

    private func markBackingFileMissing() {
        watcherObservation &+= 1
        clearPendingExternalReload()
        backingFileMissing = true
        onRemoteImageBackingChanged?()
        isDirty = true
        cancelAutosave()
        persistRecoveryNow()
    }

    // MARK: Recovery and session restoration

    private func historyIdentity(at url: URL) -> DocumentHistoryFileID? {
        guard historyRepository != nil else { return nil }
        return DocumentHistoryFileID(url: url)
    }

    private func unchangedHistoryIdentity(_ known: DocumentHistoryFileID?, at url: URL) -> DocumentHistoryFileID? {
        guard let known, historyIdentity(at: url) == known else { return nil }
        return known
    }

    private func recordHistory(_ data: Data, reason: DocumentHistoryReason, fileID: DocumentHistoryFileID?,
                               replacing previousID: DocumentHistoryFileID? = nil) {
        let continuation = previousID != nil && previousID == historyFileID ? previousID : nil
        updateHistoryIdentity(fileID, keepingLineage: continuation != nil)
        guard let fileID, let historyRepository else { return }
        if keepsLocalHistory() {
            historyRepository.record(data, format: fileFormat, reason: reason, for: fileID, replacing: continuation)
        } else if let continuation {
            historyRepository.reassociate(from: continuation, to: fileID)
        }
    }

    private func updateHistoryIdentity(_ fileID: DocumentHistoryFileID?, keepingLineage: Bool = false) {
        if fileID != historyFileID && !keepingLineage { historyLineage = UUID() }
        historyFileID = fileID
    }

    /// Viewing history never follows a path by mutating the source window.
    func captureHistorySource() throws -> DocumentHistorySource {
        guard !isClosed, !backingFileMissing else { throw DocumentHistoryFlowError.sourceChanged }
        guard editorSession.textView?.hasMarkedText() != true else { throw DocumentHistoryFlowError.composing }
        guard keepsLocalHistory() else { throw DocumentHistoryFlowError.disabled }
        guard let fileURL else { throw DocumentHistoryFlowError.untitled }
        guard let repository = historyRepository, let fileID = historyFileID else {
            throw DocumentHistoryFlowError.sourceUnavailable
        }
        return DocumentHistorySource(documentID: documentIdentity, lineage: historyLineage,
            url: fileURL, fileID: fileID, repository: repository)
    }


    private func scheduleRecovery() {
        guard recoveryRepository != nil, recoveryTask == nil, !isClosed else { return }
        // Throttle, not debounce: continuous typing still reaches disk each second.
        recoveryTask = delayedTask(after: recoveryDelay) { $0.persistRecoveryNow() }
    }

    @discardableResult
    func persistRecoveryNow() -> Bool {
        recoveryTask?.cancel()
        recoveryTask = nil
        guard !isClosed, let recoveryRepository else { return true }
        do {
            var snapshot = linkedSaveCheckpoint ?? DocumentRecoverySnapshot(
                id: recoveryID, text: text, fileURL: fileURL, identity: fileIdentity,
                format: fileFormat, fingerprint: lastKnownFingerprint, isDirty: isDirty, windowFrame: windowFrame)
            snapshot.text = text
            snapshot.requiresConflictReview = isDirty && (requiresConflictReview || approvedDiskVersion != nil) ? true : nil
            snapshot.windowFrame = windowFrame
            snapshot.updatedAt = Date()
            try recoveryRepository.write(snapshot)
            recoveryErrorReported = false
            return true
        } catch {
            if !recoveryErrorReported {
                alert = DocumentAlert(message: alertText(.alertRecoveryFailed), detail: error.localizedDescription)
                recoveryErrorReported = true
            }
            return false
        }
    }

    func restore(_ snapshot: DocumentRecoverySnapshot, openingFolderFile: FolderIndex.OpenedFile? = nil) {
        remoteImageFileReference = nil
        copyFileReference = nil
        defer {
            if snapshot.isDirty, isDirty { recoveredDraftGeneration = draftGeneration }
            onRemoteImageBackingChanged?()
        }
        historyFileID = nil
        historyLineage = UUID()
        clearLinkedSaveCheckpoint()
        recoveryID = snapshot.id
        windowFrame = snapshot.windowFrame
        fileFormat = snapshot.format
        diskFileFormat = nil
        fileIdentity = snapshot.identity
        lastKnownFingerprint = snapshot.fingerprint
        if let url = snapshot.fileURL, openingFolderFile != nil || snapshot.identity?.isFolderFile == true {
            restoreFolderDocument(snapshot, url: url, selectedFile: openingFolderFile)
            return
        }
        if snapshot.fileURL != nil, snapshot.isDirty, snapshot.linkedSave != nil {
            linkedSaveCheckpoint = snapshot
        }
        setDocumentText(snapshot.text, fileURL: snapshot.fileURL, dirty: snapshot.isDirty)
        requiresConflictReview = snapshot.requiresConflictReview == true
        if let url = snapshot.fileURL {
            do {
                guard let identity = snapshot.identity else { throw DocumentFileAccessError.identityChanged }
                let resolved = try identity.resolveVerified(fallback: url)
                fileURL = resolved
                fileIdentity = DocumentFileIdentity(url: resolved)
                let currentHash: Data
                if let checkpoint = linkedSaveCheckpoint {
                    let linkedFile = try DocumentLinkedSaveFile(at: resolved, writable: false)
                    let disk = try linkedFile.read()
                    if recognizeLinkedSave(checkpoint, at: resolved, file: linkedFile, disk: disk.data,
                                           observedHash: disk.hash) { return }
                    currentHash = disk.hash
                } else {
                    currentHash = try DocumentFileFingerprint.read(at: resolved).hash
                }
                if !snapshot.isDirty {
                    if !load(from: resolved) {
                        requiresConflictReview = true
                        reportSaveFailure(DocumentFileAccessError.contentChanged, at: resolved, automatically: false)
                    }
                } else if requiresConflictReview || linkedSaveCheckpoint != nil || snapshot.fingerprint?.contentHash != currentHash {
                    raiseExternalConflict()
                } else {
                    historyFileID = historyIdentity(at: resolved)
                }
            } catch {
                handleRestoreFailure(error, at: fileURL ?? url)
            }
            startWatchingFile()
        }
        scheduleAutosaveIfNeeded()
        persistRecoveryNow()
    }

    private func handleRestoreFailure(_ error: Error, at url: URL) {
        requiresConflictReview = true
        switch error as? DocumentFileAccessError {
        case .missing, .identityChanged: markBackingFileMissing()
        default: reportSaveFailure(error, at: url, automatically: true)
        }
    }

    private func recognizeLinkedSave(_ snapshot: DocumentRecoverySnapshot, at url: URL, file: DocumentLinkedSaveFile,
                                     disk: Data, observedHash: Data) -> Bool {
        guard let intent = snapshot.linkedSave, let key = intent.fileKey,
              file.historyID?.storageKey == key else { return false }
        if observedHash == snapshot.fingerprint?.contentHash {
            // The write never began or was rolled back completely.
            clearLinkedSaveCheckpoint()
        }
        guard let target = snapshot.format.encode(snapshot.text),
              DocumentFileFingerprint.hash(of: target) == intent.targetHash else { return false }
        if disk == target {
            finishSave(target, at: url, format: snapshot.format, references: (nil, file.historyID, nil),
                       folderBacked: false, priorHistoryID: nil)
            return true
        }
        if linkedSaveCheckpoint != nil, target.starts(with: disk) {
            linkedSaveRepairHash = observedHash
        }
        return false
    }

    /// Later keeps the draft and leaves the shared file untouched. Save can
    /// present the choice again without re-enabling autosave.
    func resolveLinkedSaveRepair(finish: Bool) {
        externalConflictRequest = nil
        guard finish, let observedHash = linkedSaveRepairHash,
              let checkpoint = linkedSaveCheckpoint, let url = fileURL else { return }
        guard let intent = checkpoint.linkedSave, let key = intent.fileKey,
              let target = checkpoint.format.encode(text),
              DocumentFileFingerprint.hash(of: target) == intent.targetHash else {
            linkedSaveRepairHash = nil
            raiseExternalConflict()
            return
        }

        do {
            let file = try DocumentLinkedSaveFile(at: url, writable: true)
            let disk = try file.read()
            // The consent applies to the observed prefix on this inode.
            let currentHash = DocumentFileFingerprint.hash(of: disk.data)
            guard file.historyID?.storageKey == key, disk.data.count < target.count,
                  currentHash == observedHash, target.starts(with: disk.data) else {
                linkedSaveRepairHash = nil
                if recognizeLinkedSave(checkpoint, at: url, file: file, disk: disk.data,
                                       observedHash: currentHash) { return }
                raiseExternalConflict()
                return
            }
            do {
                try Task.checkCancellation()
                try file.validate(matching: disk)
                try linkedSaveWrite(Data(target.dropFirst(disk.data.count)), file.handle, disk.data.count)
                guard try file.read(checkCancellation: false).data == target else { throw UnverifiedSaveDestination() }
            } catch {
                if let retry = try? file.read().data, retry.count < target.count, target.starts(with: retry) {
                    linkedSaveRepairHash = DocumentFileFingerprint.hash(of: retry)
                }
                throw error
            }
            finishSave(target, at: url, format: checkpoint.format, references: (nil, file.historyID, nil),
                       folderBacked: false, priorHistoryID: nil)
        } catch {
            alert = DocumentAlert(message: alertText(.alertCouldNotSave, url.lastPathComponent),
                                  detail: error.localizedDescription)
        }
    }

    private func restoreFolderDocument(_ snapshot: DocumentRecoverySnapshot, url: URL,
                                       selectedFile: FolderIndex.OpenedFile?) {
        let restoreURL = selectedFile?.url ?? url
        let identityMatches = snapshot.identity?.isFolderFile != true
            || selectedFile.map { snapshot.identity?.matchesFolderEntry($0.fileReference) == true } == true
        let selectedReference = identityMatches ? selectedFile?.fileReference : nil
        setDocumentText(snapshot.text, fileURL: restoreURL, dirty: snapshot.isDirty)
        requiresConflictReview = snapshot.requiresConflictReview == true
        do {
            let reference: DocumentCopyFileReference
            if let selectedReference {
                reference = selectedReference
            } else if let identity = snapshot.identity {
                reference = try identity.verifiedFolderFile(at: restoreURL)
            } else {
                throw DocumentFileAccessError.identityChanged
            }
            copyFileReference = reference
            let identity = DocumentFileIdentity(folderReference: reference)
            fileIdentity = identity
            let verifiedSelection = selectedReference != nil ? selectedFile : nil
            try verifiedSelection?.validate()
            let read = try reference.stableRead(at: restoreURL, retainingBytes: true)
            if let verifiedSelection, verifiedSelection.fingerprint.contentHash != read.hash {
                throw DocumentFileAccessError.contentChanged
            }
            let data = read.bytes
            let current = read.fingerprint
            let historyID = historyIdentity(at: restoreURL)
            if !snapshot.isDirty {
                guard let decoded = MarkdownFileDecoder.decode(data) else {
                    showUndecodableFile(restoreURL)
                    requiresConflictReview = true
                    startWatchingFile()
                    persistRecoveryNow()
                    return
                }
                installLoadedFile(decoded, url: restoreURL, data: data, fingerprint: current,
                                  identity: identity, reference: reference, historyID: historyID)
                return
            }
            if snapshot.identity?.matchesFolderEntry(reference) == true { remoteImageFileReference = reference }
            if requiresConflictReview || snapshot.fingerprint?.contentHash != current.contentHash {
                raiseExternalConflict()
            } else {
                historyFileID = historyID
            }
            startWatchingFile()
            scheduleAutosaveIfNeeded()
            persistRecoveryNow()
        } catch {
            handleRestoreFailure(error, at: restoreURL)
            startWatchingFile()
            persistRecoveryNow()
        }
    }

    /// Explicit close discards the record only after Save/Don't Save succeeded.
    /// Quit keeps records so both saved windows and untitled drafts reopen.
    @discardableResult
    func closeDocument(discardRecovery: Bool) -> Bool {
        if discardRecovery, let recoveryRepository {
            do { try recoveryRepository.remove(recoveryID) }
            catch {
                alert = DocumentAlert(message: alertText(.alertRecoveryFailed), detail: error.localizedDescription)
                return false
            }
        }
        isClosed = true
        clearPendingExternalReload()
        beginDraftGeneration()
        previewTableColumnWidths.removeAll()
        resetRemoteImageChoices()
        remoteImageFileReference = nil
        replaceRemoteResourceContext()
        renderDebounceTask?.cancel()
        renderDebounceTask = nil
        hasPendingRender = false
        copyFlow.cancel()
        headingNavigationTask?.cancel()
        headingNavigationTask = nil
        cancelAutosave()
        recoveryTask?.cancel()
        recoveryTask = nil
        stopWatchingFile()
        fileIdentity = nil
        copyFileReference = nil
        return true
    }

    /// Flush safe in-place edits on Quit. Conflicts, missing files, and edits
    /// needing an encoding decision remain in recovery without a blocking panel.
    @discardableResult
    func prepareForTermination() -> Bool {
        cancelAutosave()
        if isDirty, !hasExternalConflict, !requiresConflictReview, fileFormat.encode(text) != nil {
            _ = performSave(automatically: true)
        }
        recoveryErrorReported = false
        return persistRecoveryNow()
    }

    static var markdownTypes: [UTType] {
        FolderIndex.markdownExtensions.compactMap { UTType(filenameExtension: $0) } + [.plainText]
    }

    private static let starterMarkdown = """
    # Untitled

    Start writing in Markdown.

    - [ ] Draft
    - [ ] Review
    - [ ] Ship
    """
}

struct DocumentAlert: Identifiable {
    let id = UUID()
    let message: String
    let detail: String
}

/// One presentation of the external-change conflict prompt.
struct ExternalConflictRequest: Identifiable, Equatable {
    let id = UUID()
}
