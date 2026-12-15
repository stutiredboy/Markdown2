import AppKit
import MD2Core

/// A document's editor text system — the TextKit 1 stack and the source text
/// view — created once and kept alive across mode switches.
///
/// `NSTextView` records every undoable edit as an action whose target is the
/// text view itself, unretained, so the text view must outlive every action on
/// its undo manager. A text view built per editor would be freed by each mode
/// switch while its actions stayed on the stack, and Undo after Write → Read →
/// Write would message a deallocated object. The document therefore owns this
/// session, and with it the only text view it ever gets: each new editor scroll
/// view re-hosts that view, so the undo history and the selection survive the
/// switch.
///
/// The session is also the text view's permanent delegate, forwarding to
/// whichever coordinator is mounted (held weakly). The text view outlives every
/// editor, and without a delegate an unhosted text view has no undo manager at
/// all (it would fall back to its window's): a checkbox toggle applied through
/// it would record nothing, and the text that undo and redo change would never
/// reach the document. So while no editor is mounted — Read mode — the session
/// supplies the document's undo manager and hands the changed text straight to
/// the document, and Edit ▸ Undo keeps working there.
@MainActor
final class MarkdownEditorSession: NSObject, NSTextViewDelegate, @preconcurrency NSTextStorageDelegate {
    /// The document's undo manager: the window returns it to the Edit menu and
    /// the text view registers its edits on it.
    let undoManager: UndoManager
    let structuredEditUndo: StructuredEditUndo
    lazy var structuredCommands = StructuredCommandQueue(session: self)
    var sourceIndex = EditorSourceIndex()
    private(set) var structuredSourceRevision: UInt64 = 0
    private(set) var structuredIntentGeneration: UInt64 = 0
    let find = FindSession()
    private var isApplyingFindEdit = false
    private(set) var pasteHostGeneration: UInt64 = 0
    private(set) var pasteContextGeneration: UInt64 = 0
    var onPasteNotice: ((MarkdownPasteNotice?) -> Void)?
    private(set) var isPasteTargetOpen = true

    /// Text equality does not identify a document: opening identical bytes,
    /// relocating its backing file, or closing it must invalidate captured work.
    func invalidatePasteContext(isOpen: Bool? = nil) {
        pasteContextGeneration &+= 1
        structuredCommands.cancelPending()
        if let isOpen { isPasteTargetOpen = isOpen }
        (textView as? MarkdownSourceTextView)?.markdownPasteController.cancel()
    }

    /// A real accepted table transition invalidates an earlier conversion even
    /// before its native event applies. Keep its request ID so stale conversion
    /// retains the existing cancelled notice; refusals do not call this method.
    func acceptedStructuredTableTransition() { structuredIntentGeneration &+= 1 }
    /// Keep native edits outside SwiftUI updateNSView. An interaction harness
    /// may hold this scheduling boundary without bypassing the real button,
    /// click-time snapshot, host checks or replacement execution.
    var scheduleFindReplacement: (@escaping @MainActor () -> Void) -> Void = { operation in
        DispatchQueue.main.async { operation() }
    }
    /// Receives the new text when the text view changes while no editor is
    /// mounted (undo/redo or a checkbox toggle in Read mode).
    var onUnmountedTextChange: ((String) -> Void)?
    var onTableEditingResult: ((MarkdownTableEditing.Rejection?) -> Void)?
    var onFormatRejection: ((L10nKey) -> Void)?

    private(set) var textView: NSTextView?
    /// Keep consumption across re-hosting, just like the text and undo history.
    var lastFormatToken: UUID?
    /// A Read-mode format request reveals the source target without editing.
    var revealSelectionOnNextHost = false {
        didSet {
            guard oldValue != revealSelectionOnNextHost else { return }
            if let textView {
                NSAccessibility.post(element: textView, notification: .init(rawValue: "AXElementBusyChanged"))
            }
        }
    }
    private weak var coordinator: MarkdownEditorView.Coordinator?
    let styling = MarkdownStylingController()
    /// True while `applyUndoableEdit` runs, so the mounted editor can tell the
    /// document's own edit from typing.
    private(set) var isApplyingDocumentEdit = false

    init(undoManager: UndoManager = StructuredEditUndoManager()) {
        self.undoManager = undoManager
        self.structuredEditUndo = StructuredEditUndo(manager: undoManager)
    }

    /// The session's text view, built on first use with `text` as its content.
    func loadTextView(text: String) -> NSTextView {
        if let textView { return textView }

        // Build the TextKit 1 stack manually so the editor uses a custom layout
        // manager that paints continuous code-block backgrounds.
        let textStorage = NSTextStorage()
        textStorage.delegate = self
        let layoutManager = CodeBlockLayoutManager()
        textStorage.addLayoutManager(layoutManager)
        let textContainer = NSTextContainer(
            containerSize: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        )
        textContainer.widthTracksTextView = true
        layoutManager.addTextContainer(textContainer)

        let textView = MarkdownSourceTextView(frame: .zero, textContainer: textContainer)
        // Accept image file drops on top of whatever the text view already takes
        // (string drags for in-editor text move), so the drop handler can turn
        // dropped images into attachments without disabling text drag-and-drop.
        textView.registerForDraggedTypes(textView.registeredDraggedTypes + [.fileURL])
        textView.delegate = self
        textView.string = text
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isContinuousSpellCheckingEnabled = true
        textView.textContainerInset = NSSize(width: 58, height: 48)
        textView.backgroundColor = .textBackgroundColor
        textView.drawsBackground = true
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.markdownPasteController.onNotice = { [weak self] notice in self?.onPasteNotice?(notice) }
        self.textView = textView
        return textView
    }

    /// Makes the text view `scrollView`'s document view, taking it out of the
    /// scroll view that hosted it before, and routes its delegate callbacks to
    /// `coordinator`. SwiftUI may build the next editor before tearing down the
    /// previous one, so this does not wait for `unhost`.
    func host(in scrollView: NSScrollView, coordinator: MarkdownEditorView.Coordinator) {
        guard let textView else { return }
        pasteHostGeneration &+= 1
        structuredCommands.cancelPending()
        if let previous = textView.enclosingScrollView, previous !== scrollView {
            previous.documentView = nil
        }
        // Find highlights belong to the editor that painted them; a new editor
        // starts with no search, so none may survive the switch.
        if let layoutManager = textView.layoutManager {
            layoutManager.removeTemporaryAttribute(
                .backgroundColor,
                forCharacterRange: NSRange(location: 0, length: (textView.string as NSString).length)
            )
        }
        self.coordinator = coordinator
        if let editorHost = scrollView as? MarkdownEditorScrollView {
            editorHost.attachEditor(textView)
        } else {
            textView.frame = NSRect(origin: .zero, size: scrollView.contentSize)
            textView.minSize = NSSize(width: 0, height: scrollView.contentSize.height)
            scrollView.documentView = textView
        }
    }

    func isHosted(by coordinator: MarkdownEditorView.Coordinator) -> Bool { self.coordinator === coordinator }

    var usesTypewriterScrolling: Bool { coordinator?.usesTypewriterScrolling == true }

    func centerTypewriterCaret(in textView: NSTextView) {
        coordinator?.centerTypewriterCaret(in: textView)
    }

    /// Detaches the text view from an editor SwiftUI is tearing down, unless a
    /// newer editor has already re-hosted it.
    func unhost(from scrollView: NSScrollView, coordinator: MarkdownEditorView.Coordinator) {
        guard let textView, self.coordinator === coordinator else { return }
        self.coordinator = nil
        pasteHostGeneration &+= 1
        structuredCommands.cancelPending()
        (textView as? MarkdownSourceTextView)?.markdownPasteController.cancel()
        if textView.enclosingScrollView === scrollView {
            scrollView.documentView = nil
        }
    }

    /// Applies a document-originated change — a preview checkbox toggle — through
    /// the text view's editing path, so it lands on the undo stack in order with
    /// the user's typing and Undo reverts it. Builds the text view if the editor
    /// was never shown. Returns false, leaving the caller to change the text
    /// itself (without undo), when the text view cannot take the edit: an input
    /// method owns marked text, or its content is not `current`.
    func applyUndoableEdit(changing current: String, to newText: String) -> Bool {
        let textView = loadTextView(text: current)
        // A literal (code-unit) comparison: the edit's range is computed in UTF-16
        // offsets, which canonical-equivalence `==` would not guarantee match.
        guard let storage = textView.textStorage,
              !textView.hasMarkedText(),
              (storage.string as NSString).isEqual(to: current) else { return false }
        guard let change = TextReplacement(from: storage.string, to: newText) else { return true }

        // Its own undo group: never merged into the typing that came before.
        textView.breakUndoCoalescing()
        isApplyingDocumentEdit = true
        defer { isApplyingDocumentEdit = false }
        guard textView.shouldChangeText(in: change.range, replacementString: change.replacement) else {
            return false
        }
        storage.replaceCharacters(in: change.range, with: change.replacement)
        textView.didChangeText()
        textView.breakUndoCoalescing()
        return true
    }

    /// Use the retained source editor and its native Undo history even when
    /// Read is the only mounted surface.
    func applyPreviewFormulaEdit(changing current: String, range: NSRange, replacement: String,
                                 isCurrent: @escaping @MainActor () -> Bool) async -> Bool {
        let editor = loadTextView(text: current)
        guard coordinator == nil, !editor.hasMarkedText(),
              (editor.string as NSString).isEqual(to: current), isCurrent() else { return false }
        let selection = NSRange(location: range.location, length: replacement.utf16.count)
        if structuredEditUndo.requiresApplicationEvent {
            guard let editor = editor as? MarkdownSourceTextView,
                  let target = structuredCommands.captureTarget(in: editor),
                  (target.source as NSString).isEqual(to: current),
                  let ticket = structuredCommands.submit(
                    edit: StructuredCommandEdit(range: range, replacement: replacement, selection: selection),
                    target: target, origin: .previewFormula, validation: isCurrent
                  ) else { return false }
            return await ticket.value() == .applied
        }
        return editor.insertStructuredText(replacement, range: range, selection: selection, isCurrent: isCurrent)
    }

    /// Mirrors a change the undo history cannot describe — opening a file, a
    /// reload from disk, or any text that reached the document without passing
    /// through the editor — and clears that history: every recorded action
    /// addresses ranges of the text just replaced, so undoing one would raise or
    /// silently corrupt the document (NSDocument revert semantics). The change is
    /// applied as one minimal replacement that records no undo action, keeping
    /// the styling, layout, and selection of the text around it. Returns false,
    /// changing nothing, while an input method owns marked text; the mounted
    /// editor applies the text once composition ends.
    @discardableResult
    func resetText(to newText: String) -> Bool {
        invalidatePasteContext()
        guard let textView, let storage = textView.textStorage else {
            undoManager.removeAllActions()
            return true
        }
        guard !textView.hasMarkedText() else { return false }

        if let change = TextReplacement(from: storage.string, to: newText) {
            find.invalidateSelection()
            storage.replaceCharacters(in: change.range, with: change.replacement)
            // TextKit moves the selection with the edit; clamp defensively, since
            // restoring a selection past the end raises.
            let length = storage.length
            textView.selectedRanges = textView.selectedRanges.map { value in
                let range = value.rangeValue
                let location = min(range.location, length)
                return NSValue(range: NSRange(location: location, length: min(range.length, length - location)))
            }
            coordinator?.textWasReplaced(in: textView)
        }
        textView.breakUndoCoalescing()
        undoManager.removeAllActions()
        return true
    }

    /// A single document undo action contains both the source edit and frozen
    /// search bounds. Native text notifications still drive dirty state/style.
    @discardableResult
    func applyFindEdit(range: NSRange, replacement: String, scope: FindSession.Scope,
                       selection: NSRange? = nil, actionName: String = "Replace All") -> Bool {
        guard let textView, let storage = textView.textStorage, !textView.hasMarkedText(),
              range.location >= 0, range.location <= storage.length,
              range.length >= 0, range.length <= storage.length - range.location else { return false }
        let original = (storage.string as NSString).substring(with: range)
        let oldScope = find.scope
        let oldSelection = textView.selectedRange()
        let inverseRange = NSRange(location: range.location, length: (replacement as NSString).length)
        let isHistory = undoManager.isUndoing || undoManager.isRedoing
        textView.breakUndoCoalescing()
        // Register exactly one inverse operation; disable NSTextView's separate
        // text-only record so redo cannot restore text with stale search bounds.
        undoManager.disableUndoRegistration()
        let allowed = textView.shouldChangeText(in: range, replacementString: replacement)
        undoManager.enableUndoRegistration()
        guard allowed else { return false }
        if !isHistory { undoManager.beginUndoGrouping() }
        undoManager.registerUndo(withTarget: self) { session in
            // Pre-Swift 6.2 SDKs import this handler as nonisolated. This
            // document's AppKit undo manager invokes it synchronously on the
            // main thread; keep the inverse inside the current undo/redo group.
            MainActor.assumeIsolated { () -> Void in
                session.applyFindEdit(range: inverseRange, replacement: original, scope: oldScope,
                                      selection: oldSelection, actionName: actionName)
            }
        }
        isApplyingFindEdit = true
        find.replacementCount = nil
        storage.replaceCharacters(in: range, with: replacement)
        find.scope = scope
        let target = selection ?? NSRange(location: inverseRange.location + inverseRange.length, length: 0)
        textView.setSelectedRange(target)
        textView.didChangeText()
        isApplyingFindEdit = false
        undoManager.setActionName(actionName)
        if !isHistory { undoManager.endUndoGrouping() }
        textView.breakUndoCoalescing()
        return true
    }

    // MARK: NSTextViewDelegate

    func undoManager(for view: NSTextView) -> UndoManager? {
        undoManager
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        coordinator?.textView(textView, doCommandBy: commandSelector) ?? false
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        pasteContextGeneration &+= 1
        if let textView { structuredCommands.observedContextChange(in: textView, selectionChanged: true) }
        if let textView, textView.window?.firstResponder === textView { find.rememberSelection(in: textView) }
        coordinator?.textViewDidChangeSelection(notification)
    }

    func textDidChange(_ notification: Notification) {
        pasteContextGeneration &+= 1
        if let textView { structuredCommands.observedContextChange(in: textView, selectionChanged: false) }
        if let textView, !textView.hasMarkedText(), !isApplyingFindEdit { find.invalidateSelection() }
        if let coordinator {
            coordinator.textDidChange(notification)
        } else if let textView, !textView.hasMarkedText() {
            onUnmountedTextChange?(textView.string)
        }
    }

    func scheduleFinishedComposition(in textView: NSTextView) {
        if let coordinator {
            coordinator.scheduleStyle(in: textView)
        } else {
            styling.schedule(in: textView, sourceRevision: { [weak self] in self?.structuredSourceRevision })
        }
    }

    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        sourceIndex.invalidate(from: editedRange.location)
        structuredSourceRevision &+= 1
        if let textView { structuredCommands.observedCharacterChange(in: textView, range: editedRange, delta: delta) }
        styling.recordCharacterEdit(in: textStorage, revision: structuredSourceRevision, range: editedRange, delta: delta)
    }
}

/// The single replacement that turns one text into another: the UTF-16 range of
/// the old text between the two texts' common prefix and suffix, and the new
/// text that replaces it. Editing only that range leaves the attributes,
/// layout, and selection of everything around the change alone.
struct TextReplacement: Equatable {
    let range: NSRange
    let replacement: String

    /// `nil` when the texts are identical. The boundaries never split a
    /// surrogate pair, so `replacement` is always well-formed.
    init?(from old: String, to new: String) {
        let oldUnits = Array(old.utf16)
        let newUnits = Array(new.utf16)
        let shorter = min(oldUnits.count, newUnits.count)

        var prefix = 0
        while prefix < shorter, oldUnits[prefix] == newUnits[prefix] { prefix += 1 }
        if prefix == oldUnits.count, prefix == newUnits.count { return nil }
        if prefix > 0, UTF16.isLeadSurrogate(oldUnits[prefix - 1]) { prefix -= 1 }

        var suffix = 0
        while suffix < shorter - prefix,
              oldUnits[oldUnits.count - 1 - suffix] == newUnits[newUnits.count - 1 - suffix] {
            suffix += 1
        }
        if suffix > 0, UTF16.isTrailSurrogate(oldUnits[oldUnits.count - suffix]) { suffix -= 1 }

        range = NSRange(location: prefix, length: oldUnits.count - suffix - prefix)
        replacement = (new as NSString).substring(
            with: NSRange(location: prefix, length: newUnits.count - suffix - prefix)
        )
    }
}
