import Combine
import Darwin
import Foundation
import MD2Core
import Testing
@testable import MD2App

/// Exercise the same comparison and revision-bound consent as the window.
@MainActor
func resolveDisplayedConflict(in store: DocumentStore, reloadingFromDisk: Bool) async throws {
    let comparison = try #require(await store.externalConflictComparison())
    try #require(await store.resolveExternalConflict(comparison, reloadingFromDisk: reloadingFromDisk))
}

/// Test double: the store's injectable watcher, driven manually.
@MainActor
private final class FakeFileWatcher: DocumentFileWatching {
    var onEvent: (() -> Void)?
    private(set) var watchedURLs: [URL] = []
    private(set) var stopCount = 0

    func watch(url: URL) { watchedURLs.append(url) }
    func stop() { stopCount += 1 }
    func fire() { onEvent?() }
}

@MainActor
private func waitUntil(
    timeout: TimeInterval = 3,
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 30_000_000)
    }
    return condition()
}

/// Observe the request before the edit enqueues the real autosave. Keep the
/// original timeout and require the published request to be the current draft's.
private struct EncodingRequestReceipt {
    let id: UUID
    let instant: ContinuousClock.Instant

    func timelyID(replacing previous: UUID?, after start: ContinuousClock.Instant,
                  through deadline: ContinuousClock.Instant) -> UUID? {
        guard id != previous, instant >= start, instant <= deadline else { return nil }
        return id
    }
}

private struct EncodingWaitSample: Sendable {
    let isDeadline: Bool
    let started: ContinuousClock.Instant
    let finished: ContinuousClock.Instant
}

@MainActor
private func observeEncodingRequest(
    in store: DocumentStore, phase: String, after change: () throws -> Void
) async throws -> DocumentStore.EncodingConversionRequest {
    let previous = store.encodingConversionRequest?.id
    let clock = ContinuousClock()
    let start = clock.now
    var receipt: EncodingRequestReceipt?
    let priorAlert = store.alert?.id
    let (requests, continuation) = AsyncStream.makeStream(of: UUID.self, bufferingPolicy: .bufferingNewest(1))
    let observation = store.$encodingConversionRequest.sink { request in
        if let request, request.id != previous, receipt == nil {
            receipt = .init(id: request.id, instant: clock.now)
            continuation.yield(request.id)
        }
    }
    defer {
        observation.cancel()
        continuation.finish()
    }
    let changeStarted = clock.now
    try change()
    let changed = clock.now
    let deadline = changed.advanced(by: .seconds(15))
    var mainActorStarted: ContinuousClock.Instant?
    var mainActorWake: ContinuousClock.Instant?
    let witness = Task { @MainActor in
        mainActorStarted = clock.now
        do { try await clock.sleep(until: changed.advanced(by: .milliseconds(40))) } catch { return }
        mainActorWake = clock.now
    }
    defer { witness.cancel() }
    let (firstWaiter, otherWaiter) = await withTaskGroup(of: EncodingWaitSample.self) { group in
        group.addTask {
            let started = clock.now
            var iterator = requests.makeAsyncIterator()
            _ = await iterator.next()
            return .init(isDeadline: false, started: started, finished: clock.now)
        }
        group.addTask {
            let started = clock.now
            try? await clock.sleep(until: deadline)
            return .init(isDeadline: true, started: started, finished: clock.now)
        }
        let first = await group.next()
        group.cancelAll()
        return (first, await group.next())
    }
    let observed = clock.now
    let deadlineWaiter = firstWaiter?.isDeadline == true ? firstWaiter : otherWaiter
    let first = firstWaiter.map { $0.isDeadline ? "deadline" : "request" } ?? "unavailable"

    // Signed offsets from the end of the edit. These describe scheduling and
    // observation only; the receipt's instant still determines acceptance.
    func milliseconds(_ instant: ContinuousClock.Instant?) -> String {
        guard let instant else { return "unavailable" }
        let span = changed.duration(to: instant).components
        return String(span.seconds * 1_000 + span.attoseconds / 1_000_000_000_000_000)
    }
    // The group wakes the observer. If both children resume together, only
    // the timestamp taken synchronously at publication establishes timeliness.
    let received = receipt?.timelyID(replacing: previous, after: start, through: deadline)
    let id = try #require(received, """
        No timely autosave encoding request. phase=\(phase) published=\(receipt != nil) \
        current=\(store.encodingConversionRequest != nil) newAlert=\(store.alert?.id != priorAlert) \
        actorResponded=\(mainActorWake.map { $0 <= deadline } ?? false) \
        dirty=\(store.isDirty) conflict=\(store.hasExternalConflict) \
        backingMissing=\(store.backingFileMissing) executing=\(store.autosaveExecutionID != nil) \
        firstWaiter=\(first) editStartMs=\(milliseconds(changeStarted)) publishedMs=\(milliseconds(receipt?.instant)) \
        actorStartMs=\(milliseconds(mainActorStarted)) actorWakeMs=\(milliseconds(mainActorWake)) \
        deadlineStartMs=\(milliseconds(deadlineWaiter?.started)) deadlineReturnMs=\(milliseconds(deadlineWaiter?.finished)) \
        observedMs=\(milliseconds(observed))
        """)
    let current = try #require(store.encodingConversionRequest)
    try #require(current.id == id)
    return current
}

@MainActor
private func requireLoadedEncodingFixture(_ store: DocumentStore, watcher: FakeFileWatcher,
                                          url: URL, original: Data) throws {
    try #require(store.fileURL == url && watcher.watchedURLs == [url])
    try #require(store.text == "周报" && store.fileFormat.encoding == .gbk && !store.isDirty)
    try #require(store.lastKnownFingerprint?.contentHash == DocumentFileFingerprint.hash(of: original))
    try #require(store.alert == nil && !store.hasExternalConflict && !store.backingFileMissing)
    try #require(store.fileFormat.encode("周报🚀") == nil)
}

@MainActor
private func settle(_ seconds: TimeInterval = 0.4) async {
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
}

private func makeTempDocument(_ content: String, name: String = "doc.md") throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("md2-external-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent(name)
    try content.write(to: url, atomically: true, encoding: .utf8)
    return url
}

struct DocumentFileFingerprintTests {
    @Test func sameBytesCompareUnchangedAcrossDates() {
        let data = Data("# Doc\n".utf8)
        let older = DocumentFileFingerprint(modificationDate: Date(timeIntervalSince1970: 1), contentHash: DocumentFileFingerprint.hash(of: data))
        let newer = DocumentFileFingerprint(modificationDate: Date(), contentHash: DocumentFileFingerprint.hash(of: data))
        #expect(DocumentFileFingerprint.comparison(lastKnown: older, current: newer) == .unchanged)
    }

    @Test func differentBytesCompareContentChanged() {
        let a = DocumentFileFingerprint(modificationDate: nil, contentHash: DocumentFileFingerprint.hash(of: Data("a".utf8)))
        let b = DocumentFileFingerprint(modificationDate: nil, contentHash: DocumentFileFingerprint.hash(of: Data("b".utf8)))
        #expect(DocumentFileFingerprint.comparison(lastKnown: a, current: b) == .contentChanged)
    }

    @Test func missingFileComparesMissing() {
        let a = DocumentFileFingerprint(modificationDate: nil, contentHash: DocumentFileFingerprint.hash(of: Data("a".utf8)))
        #expect(DocumentFileFingerprint.comparison(lastKnown: a, current: nil) == .missing)
    }

    @Test func currentReadsDiskAndReportsMissing() throws {
        let url = try makeTempDocument("# On disk\n")
        let current = DocumentFileFingerprint.current(at: url)
        #expect(current != nil)
        #expect(current?.contentHash == DocumentFileFingerprint.hash(of: Data("# On disk\n".utf8)))
        try FileManager.default.removeItem(at: url)
        #expect(DocumentFileFingerprint.current(at: url) == nil)
    }
}

struct ExternalChangeDecisionTests {
    @Test func decisionMatrix() {
        #expect(ExternalChangeDecision.action(for: .unchanged, isDirty: false) == .ignore)
        #expect(ExternalChangeDecision.action(for: .unchanged, isDirty: true) == .ignore)
        #expect(ExternalChangeDecision.action(for: .contentChanged, isDirty: false) == .reloadPreservingViewport)
        #expect(ExternalChangeDecision.action(for: .contentChanged, isDirty: true) == .presentConflict)
        #expect(ExternalChangeDecision.action(for: .missing, isDirty: false) == .markDeletedDirty)
        #expect(ExternalChangeDecision.action(for: .missing, isDirty: true) == .markDeletedDirty)
    }
}

@MainActor
struct DocumentExternalChangeTests {
    private func makeStore(_ watcher: FakeFileWatcher) -> DocumentStore {
        DocumentStore(fileWatcherFactory: { watcher })
    }

    @Test func loadAttachesWatcherAndCloseDetaches() throws {
        let watcher = FakeFileWatcher()
        let store = makeStore(watcher)
        let url = try makeTempDocument("# Doc\n")
        store.open(url)
        #expect(watcher.watchedURLs == [url])
        store.stopWatchingFile()
        #expect(watcher.stopCount == 1)
    }

    @Test func ownSaveEventIsIgnored() async throws {
        let watcher = FakeFileWatcher()
        let store = makeStore(watcher)
        let url = try makeTempDocument("# Doc\n")
        store.open(url)
        store.text = "# Doc\n\nEdited body."
        #expect(store.save())
        watcher.fire()
        await settle()
        #expect(!store.hasExternalConflict)
        #expect(store.pendingExternalReload == nil)
        #expect(store.text == "# Doc\n\nEdited body.")
    }

    @Test func cleanExternalEditAutoReloadsPreservingIdentity() async throws {
        let watcher = FakeFileWatcher()
        let store = makeStore(watcher)
        let url = try makeTempDocument("# Doc\n")
        store.open(url)
        let identity = store.documentIdentity

        try "# Doc\n\nChanged outside.\n".write(to: url, atomically: true, encoding: .utf8)
        watcher.fire()
        let requested = await waitUntil { store.pendingExternalReload != nil }
        #expect(requested)

        store.completeExternalReload(anchor: nil)
        #expect(store.text == "# Doc\n\nChanged outside.\n")
        #expect(!store.isDirty)
        #expect(store.documentIdentity == identity)
        #expect(!store.hasExternalConflict)
    }

    @Test func metadataOnlyTouchIsIgnored() async throws {
        let watcher = FakeFileWatcher()
        let store = makeStore(watcher)
        let url = try makeTempDocument("# Doc\n")
        store.open(url)

        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(60)],
            ofItemAtPath: url.path
        )
        watcher.fire()
        await settle()
        #expect(store.pendingExternalReload == nil)
        #expect(!store.hasExternalConflict)
        #expect(store.text == "# Doc\n")
    }

    @Test func dirtyExternalEditRaisesConflictAndKeepMineOverwrites() async throws {
        let watcher = FakeFileWatcher()
        let store = makeStore(watcher)
        let url = try makeTempDocument("# Doc\n")
        store.open(url)
        store.text = "# Doc\n\nMy unsaved edit."

        try "# Doc\n\nExternal edit.\n".write(to: url, atomically: true, encoding: .utf8)
        watcher.fire()
        let conflicted = await waitUntil { store.hasExternalConflict }
        #expect(conflicted)
        #expect(store.text == "# Doc\n\nMy unsaved edit.")
        #expect(store.externalConflictRequest != nil)

        // A save while the conflict is unresolved never writes.
        #expect(!store.save())
        #expect(try String(contentsOf: url, encoding: .utf8) == "# Doc\n\nExternal edit.\n")

        try await resolveDisplayedConflict(in: store, reloadingFromDisk: false)
        #expect(!store.hasExternalConflict)
        #expect(store.save())
        #expect(try String(contentsOf: url, encoding: .utf8) == "# Doc\n\nMy unsaved edit.")
    }

    @Test func conflictReloadFromDiskDiscardsEdits() async throws {
        let watcher = FakeFileWatcher()
        let store = makeStore(watcher)
        let url = try makeTempDocument("# Doc\n")
        store.open(url)
        store.text = "# Doc\n\nMy unsaved edit."

        try "# Doc\n\nExternal edit.\n".write(to: url, atomically: true, encoding: .utf8)
        watcher.fire()
        let conflicted = await waitUntil { store.hasExternalConflict }
        #expect(conflicted)

        try await resolveDisplayedConflict(in: store, reloadingFromDisk: true)
        let requested = await waitUntil { store.pendingExternalReload != nil }
        #expect(requested)
        store.completeExternalReload(anchor: nil)

        #expect(store.text == "# Doc\n\nExternal edit.\n")
        #expect(!store.isDirty)
        #expect(!store.hasExternalConflict)
    }

    @Test func comparisonAndCopyKeepOriginalPausedUntilAnExplicitChoice() async throws {
        let url = try makeTempDocument("")
        let directory = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let format = MarkdownFileFormat(encoding: .utf16LE, hasBOM: true, lineEnding: .crlf)
        let base = "第一段\r\n\r\n第二段\r\n"
        let editor = base.replacingOccurrences(of: "第一段", with: "编辑器修改第一段")
        let disk = base.replacingOccurrences(of: "第二段", with: "磁盘修改第二段")
        try #require(format.encode(base)).write(to: url)
        let watcher = FakeFileWatcher()
        let recovery = DocumentRecoveryRepository(directory: directory.appendingPathComponent("Recovery"))
        let store = DocumentStore(fileWatcherFactory: { watcher }, recoveryRepository: recovery,
                                  autosaveDelay: 0.01, maximumAutosaveDelay: 0.03)
        defer { store.closeDocument(discardRecovery: true) }
        store.open(url)
        store.text = editor
        let diskBytes = try #require(format.encode(disk))
        try diskBytes.write(to: url)
        #expect(!store.save())
        let comparison = try #require(await store.externalConflictComparison())
        #expect(comparison.editorText == editor)
        #expect(comparison.diskText == disk)
        #expect(comparison.editorFormat == format && comparison.diskFormat == format)
        let receipt = try #require(await store.copyFlow.create(from: store, text: { L10n.text($0, language: .english) },
                                                               chooseName: { _ in "Manuscript Copy.md" }))
        #expect(try Data(contentsOf: receipt.destinationURL) == format.encode(editor))
        #expect(store.prepareForTermination())
        #expect(try recovery.load().first?.text == editor)
        store.deferExternalConflict()
        // Simulate a later watcher notification. It must not reopen a dismissed sheet.
        watcher.fire()
        await settle(0.12)
        #expect(store.externalConflictRequest == nil)
        #expect(store.hasExternalConflict && store.isDirty)
        #expect(try Data(contentsOf: url) == diskBytes)
        #expect(!store.save())
        #expect(store.externalConflictRequest != comparison.request)
        #expect(await !store.resolveExternalConflict(comparison, reloadingFromDisk: false))
        try await resolveDisplayedConflict(in: store, reloadingFromDisk: false)
        #expect(await waitUntil { !store.isDirty })
        #expect(try Data(contentsOf: url) == format.encode(editor))
    }

    @Test(arguments: [true, false])
    func decisionRejectsNewerDiskOrEditorRevision(reload: Bool) async throws {
        let url = try makeTempDocument("Base")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = makeStore(FakeFileWatcher())
        defer { store.closeDocument(discardRecovery: true) }
        store.open(url)
        store.text = "Editor draft"
        try Data("Disk version 1".utf8).write(to: url)
        #expect(!store.save())
        let original = try #require(await store.externalConflictComparison())
        try Data("Disk version 2".utf8).write(to: url)
        #expect(await !store.resolveExternalConflict(original, reloadingFromDisk: reload))
        let refreshed = try #require(await store.externalConflictComparison())
        #expect(refreshed.diskText == "Disk version 2")
        store.text = "More editor edits"
        #expect(await !store.resolveExternalConflict(refreshed, reloadingFromDisk: reload))
        #expect(store.hasExternalConflict && store.isDirty && store.pendingExternalReload == nil)
        #expect(try Data(contentsOf: url) == Data("Disk version 2".utf8))
    }

    @Test(arguments: [true, false])
    func encodingConversionInvalidatesComparedEditorFormat(duringViewportCapture: Bool) async throws {
        let url = try makeTempDocument("")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let gbk = Data([0xd6, 0xdc, 0xb1, 0xa8]) // 周报
        try gbk.write(to: url)
        let watcher = FakeFileWatcher()
        let store = DocumentStore(fileWatcherFactory: { watcher }, autosaveDelay: 0.01)
        defer { store.closeDocument(discardRecovery: true) }
        store.open(url)
        try #require(store.fileFormat.encoding == .gbk)
        let editor = "周报🚀"
        store.text = editor
        try #require(try await waitForDocumentState { store.encodingConversionRequest != nil })
        #expect(try Data(contentsOf: url) == gbk)
        let disk = Data("External text".utf8)
        try disk.write(to: url)
        watcher.fire()
        try #require(try await waitForDocumentState { store.hasExternalConflict })
        let comparison = try #require(await store.externalConflictComparison())
        try #require(comparison.editorFormat.encoding == .gbk)
        if duringViewportCapture {
            try #require(await store.resolveExternalConflict(comparison, reloadingFromDisk: true))
        }

        // The outstanding encoding sheet can complete without changing a single code unit.
        let encoding = try #require(store.encodingConversionRequest)
        store.resolveEncodingConversion(requestID: encoding.id, convertToUTF8: true)
        if duringViewportCapture {
            store.completeExternalReload(anchor: nil)
        } else {
            #expect(await !store.resolveExternalConflict(comparison, reloadingFromDisk: false))
        }
        #expect(store.hasExternalConflict && store.isDirty && store.text == editor)
        #expect(store.fileFormat.encoding == .utf8)
        #expect(try Data(contentsOf: url) == disk)
        let refreshed = try #require(await store.externalConflictComparison())
        #expect(refreshed.editorFormat.encoding == .utf8 && refreshed.editorText == editor)
    }

    @Test(arguments: [true, false])
    func reloadRejectsDiskChangeDuringViewportCapture(replacedWithIdenticalBytes: Bool) async throws {
        let url = try makeTempDocument("Base")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = makeStore(FakeFileWatcher())
        defer { store.closeDocument(discardRecovery: true) }
        store.open(url)
        store.text = "Editor draft"
        try Data("Disk version 1".utf8).write(to: url)
        #expect(!store.save())
        try await resolveDisplayedConflict(in: store, reloadingFromDisk: true)
        try #require(store.pendingExternalReload != nil && store.hasExternalConflict)
        #expect(!store.save())
        let latest = Data((replacedWithIdenticalBytes ? "Disk version 1" : "Disk version 2").utf8)
        try latest.write(to: url, options: replacedWithIdenticalBytes ? .atomic : [])
        store.completeExternalReload(anchor: nil)
        #expect(store.text == "Editor draft" && store.isDirty)
        #expect(store.hasExternalConflict && store.externalConflictRequest != nil)
        #expect(try Data(contentsOf: url) == latest)
    }

    enum EncodingReplyBoundary: CaseIterable {
        case edited, reloaded, openedAnotherFile, closed, restored
    }

    @Test func anAutosaveNotificationIsJudgedAtPublicationEvenIfTheTimeoutWakesFirst() {
        let start = ContinuousClock().now
        let deadline = start.advanced(by: .seconds(15))
        let previous = UUID(), published = UUID()
        let onTime = EncodingRequestReceipt(id: published, instant: deadline)
        // A reader delayed past the deadline can receive the timer's nil
        // result first even though the request was already published.
        #expect(onTime.timelyID(replacing: previous, after: start, through: deadline) == published)
        let late = EncodingRequestReceipt(id: published, instant: deadline.advanced(by: .nanoseconds(1)))
        #expect(late.timelyID(replacing: previous, after: start, through: deadline) == nil)
        let stale = EncodingRequestReceipt(id: previous, instant: deadline)
        #expect(stale.timelyID(replacing: previous, after: start, through: deadline) == nil)
        let early = EncodingRequestReceipt(id: published, instant: start.advanced(by: .nanoseconds(-1)))
        #expect(early.timelyID(replacing: previous, after: start, through: deadline) == nil)
    }

    @Test(.serialized, arguments: EncodingReplyBoundary.allCases, [true, false])
    func encodingSheetReplyIsBoundToDraft(boundary: EncodingReplyBoundary, confirm: Bool) async throws {
        let url = try makeTempDocument("")
        let directory = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let other = directory.appendingPathComponent("another.md")
        let original = Data([0xd6, 0xdc, 0xb1, 0xa8])
        try original.write(to: url)
        try original.write(to: other)
        let recovery = DocumentRecoveryRepository(directory: directory.appendingPathComponent("drafts"))
        let watcher = FakeFileWatcher()
        let store = DocumentStore(fileWatcherFactory: { watcher }, recoveryRepository: recovery,
                                  autosaveDelay: 0.04, recoveryDelay: 30)
        defer { store.closeDocument(discardRecovery: true) }
        store.open(url)
        try requireLoadedEncodingFixture(store, watcher: watcher, url: url, original: original)
        let view = store.editorSession.loadTextView(text: store.text)
        store.undoManager.groupsByEvent = false
        func edit(to text: String) throws {
            store.undoManager.beginUndoGrouping()
            defer { store.undoManager.endUndoGrouping() }
            try #require(store.editorSession.applyUndoableEdit(changing: store.text, to: text))
        }
        let requestA = try await observeEncodingRequest(in: store, phase: "firstEdit") { try edit(to: "周报🚀") }

        var expectedDisk = original
        var requestB: DocumentStore.EncodingConversionRequest?
        switch boundary {
        case .edited:
            let next = try await observeEncodingRequest(in: store, phase: "secondEdit") { try edit(to: "周报🚀 B") }
            requestB = next
            #expect(next.id != requestA.id)
        case .reloaded:
            expectedDisk += Data(" 2".utf8)
            try expectedDisk.write(to: url)
            watcher.fire()
            try #require(await waitUntil(timeout: 15) { store.hasExternalConflict })
            try await resolveDisplayedConflict(in: store, reloadingFromDisk: true)
            store.completeExternalReload(anchor: nil)
            #expect(!store.isDirty && store.text == "周报 2")
        case .openedAnotherFile:
            store.open(other)
            #expect(store.fileURL == other && !store.isDirty)
        case .closed:
            #expect(store.persistRecoveryNow())
            #expect(store.closeDocument(discardRecovery: false))
        case .restored:
            #expect(store.persistRecoveryNow())
            let snapshot = try #require(recovery.load().first)
            let next = try await observeEncodingRequest(in: store, phase: "restoreDraft") { store.restore(snapshot) }
            requestB = next
            #expect(next.id != requestA.id)
        }

        let retainedURL = try #require(store.fileURL)
        let diskIdentity = try DocumentFileFingerprint.read(at: retainedURL).stamp.identity
        let selection = view.selectedRange()
        let hadUndo = store.undoManager.canUndo, wasDirty = store.isDirty, draft = store.text
        let beforeRecovery = try recovery.load().first
        store.resolveEncodingConversion(requestID: requestA.id, convertToUTF8: confirm)
        #expect(store.encodingConversionRequest?.id == requestB?.id)
        #expect(store.fileURL == retainedURL && store.fileFormat.encoding == .gbk)
        #expect(store.isDirty == wasDirty && store.text == draft)
        #expect(store.undoManager.canUndo == hadUndo && view.selectedRange() == selection)
        #expect(try Data(contentsOf: url) == expectedDisk)
        #expect(try Data(contentsOf: other) == original)
        #expect(try DocumentFileFingerprint.read(at: retainedURL).stamp.identity == diskIdentity)
        let afterRecovery = try recovery.load().first
        #expect(afterRecovery?.format == beforeRecovery?.format && afterRecovery?.text == beforeRecovery?.text)
        #expect(afterRecovery?.fingerprint == beforeRecovery?.fingerprint)
        if let requestB {
            store.resolveEncodingConversion(requestID: requestB.id, convertToUTF8: true)
            #expect(store.encodingConversionRequest == nil && !store.isDirty)
            #expect(try Data(contentsOf: url) == Data(draft.utf8))
        }
    }

    @Test(.serialized, arguments: [true, false])
    func confirmedFormatSurvivesFailedSaveAndRecovery(automatic: Bool) async throws {
        let url = try makeTempDocument("")
        let directory = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = Data([0xd6, 0xdc, 0xb1, 0xa8])
        let draft = "周报🚀"
        try original.write(to: url)
        let recovery = DocumentRecoveryRepository(directory: directory.appendingPathComponent("drafts"))
        let watcher = FakeFileWatcher()
        var manualConfirmations = 0
        let store = DocumentStore(fileWatcherFactory: { watcher }, recoveryRepository: recovery,
                                  autosaveDelay: automatic ? 0.04 : 30, confirmEncodingConversion: { _ in
                                      manualConfirmations += 1
                                      return true
                                  })
        defer { store.closeDocument(discardRecovery: true) }
        store.open(url)
        try requireLoadedEncodingFixture(store, watcher: watcher, url: url, original: original)
        let before = try DocumentFileFingerprint.read(at: url)
        store.copySaveIO.writeTemporary = { _, _ in throw POSIXError(.ENOSPC) }
        if automatic {
            let request = try await observeEncodingRequest(in: store, phase: "automaticFailure") { store.text = draft }
            store.resolveEncodingConversion(requestID: request.id, convertToUTF8: true)
        } else {
            store.text = draft
            #expect(!store.save())
        }
        #expect(manualConfirmations == (automatic ? 0 : 1))
        #expect(store.isDirty && store.encodingConversionRequest == nil)
        let snapshot = try #require(recovery.load().first)
        #expect(store.fileFormat.encoding == (automatic ? .utf8 : .gbk))
        #expect(snapshot.isDirty && snapshot.text == draft && snapshot.format == store.fileFormat)
        #expect(snapshot.fingerprint?.contentHash == before.hash)
        #expect(try Data(contentsOf: url) == original)
        #expect(try DocumentFileFingerprint.read(at: url).stamp.identity == before.stamp.identity)
        #expect(store.prepareForTermination())
        #expect(store.closeDocument(discardRecovery: false))

        let restored = DocumentStore(fileWatcherFactory: { FakeFileWatcher() }, recoveryRepository: recovery,
                                     autosaveDelay: 30)
        defer { restored.closeDocument(discardRecovery: true) }
        restored.restore(snapshot)
        let external = original + Data(" 2".utf8)
        try external.write(to: url)
        #expect(!restored.save())
        try await resolveDisplayedConflict(in: restored, reloadingFromDisk: false)
        let newer = original + Data(" 3".utf8)
        var staged = false
        restored.copySaveIO.writeTemporary = { data, temporary in
            staged = true
            try data.write(to: temporary)
            try newer.write(to: url)
        }
        if automatic {
            #expect(!restored.save())
        } else {
            restored.convertRecoveredDraftToUTF8()
        }
        #expect(staged && restored.hasExternalConflict && restored.isDirty)
        #expect(try Data(contentsOf: url) == newer)
        #expect(try DocumentFileFingerprint.read(at: url).stamp.identity == before.stamp.identity)
        #expect(try recovery.load().first?.format.encoding == .utf8)
        #expect(try recovery.load().first?.requiresConflictReview == true)
        try await resolveDisplayedConflict(in: restored, reloadingFromDisk: false)
        restored.copySaveIO = DocumentCopySaveIO()
        #expect(restored.save() && !restored.isDirty)
        #expect(try Data(contentsOf: url) == Data(draft.utf8))
    }

    @Test(arguments: [true, false])
    func aDisappearedConflictFileCanBeSavedElsewhere(deletedBeforeDeferral: Bool) async throws {
        let url = try makeTempDocument("Base")
        let directory = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let newURL = directory.appendingPathComponent("Recovered.md")
        var saveLocationRequests = 0
        let store = DocumentStore(saveLocationPicker: { _ in
            saveLocationRequests += 1
            return newURL
        }, fileWatcherFactory: { FakeFileWatcher() })
        defer { store.closeDocument(discardRecovery: true) }
        store.open(url)
        store.text = "Editor draft"
        try Data("Disk".utf8).write(to: url)
        #expect(!store.save())
        let comparison = try #require(await store.externalConflictComparison())
        if deletedBeforeDeferral {
            try FileManager.default.removeItem(at: url)
            #expect(await !store.resolveExternalConflict(comparison, reloadingFromDisk: false))
            #expect(await store.externalConflictComparison() == nil)
            store.deferExternalConflict()
        } else {
            store.deferExternalConflict()
            #expect(store.canReviewExternalConflict)
            try FileManager.default.removeItem(at: url)
            store.reviewExternalConflict()
            #expect(!store.canReviewExternalConflict)
            #expect(store.externalConflictRequest == nil)
            #expect(store.text == "Editor draft" && store.isDirty)
        }
        #expect(saveLocationRequests == 0)
        #expect(store.save())
        #expect(saveLocationRequests == 1)
        #expect(try Data(contentsOf: newURL) == Data("Editor draft".utf8))
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func malformedDiskBytesCanBePreservedWithACopyOrExplicitlyReplaced() async throws {
        let url = try makeTempDocument("Base")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = makeStore(FakeFileWatcher())
        defer { store.closeDocument(discardRecovery: true) }
        store.open(url)
        store.text = "Editor draft"
        let invalid = Data([0xff, 0xfe, 0xff]) // An incomplete UTF-16 code unit after a BOM.
        try invalid.write(to: url)
        #expect(!store.save())
        let comparison = try #require(await store.externalConflictComparison())
        #expect(comparison.diskText == nil && comparison.diskFormat == nil)
        #expect(await !store.resolveExternalConflict(comparison, reloadingFromDisk: true))
        let receipt = try #require(await store.copyFlow.create(from: store, text: { L10n.text($0, language: .english) },
                                                               chooseName: { _ in "Copy.md" }))
        #expect(try Data(contentsOf: receipt.destinationURL) == Data("Editor draft".utf8))
        #expect(try Data(contentsOf: url) == invalid)
        #expect(await store.resolveExternalConflict(comparison, reloadingFromDisk: false))
        #expect(store.save())
        #expect(try Data(contentsOf: url) == Data("Editor draft".utf8))
    }

    @Test func writeAbortsOnUnseenExternalChange() async throws {
        let watcher = FakeFileWatcher()
        let store = makeStore(watcher)
        let url = try makeTempDocument("# Doc\n")
        store.open(url)
        store.text = "# Doc\n\nMy unsaved edit."

        // External change lands without any watcher event (the race the
        // write-time check closes).
        try "# Doc\n\nExternal edit.\n".write(to: url, atomically: true, encoding: .utf8)
        #expect(!store.save())
        #expect(store.hasExternalConflict)
        #expect(try String(contentsOf: url, encoding: .utf8) == "# Doc\n\nExternal edit.\n")
    }

    @Test func keepingCleanEditorVersionMarksItUnsavedUntilAutosaveRestoresDisk() async throws {
        let url = try makeTempDocument("base")
        let directory = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recovery = DocumentRecoveryRepository(directory: directory.appendingPathComponent("Recovery"))
        let store = DocumentStore(fileWatcherFactory: { FakeFileWatcher() }, recoveryRepository: recovery,
                                  autosaveDelay: 0.5)
        defer { store.closeDocument(discardRecovery: true) }
        store.open(url)
        try #require(store.text == "base" && !store.isDirty)

        let theirs = Data("theirs".utf8)
        // Do not fire the watcher. Save must discover the external write first.
        try theirs.write(to: url, options: .atomic)
        #expect(!store.save())
        try #require(store.hasExternalConflict)
        try await resolveDisplayedConflict(in: store, reloadingFromDisk: false)

        #expect(!store.hasExternalConflict)
        #expect(store.text == "base")
        #expect(try Data(contentsOf: url) == theirs)
        #expect(store.isDirty)
        let snapshot = try #require(try recovery.load().first)
        #expect(snapshot.text == "base" && snapshot.isDirty)

        // Autosave shares the main actor with the rest of the parallel suite.
        try #require(await waitUntil(timeout: 30) { !store.isDirty })
        #expect(try Data(contentsOf: url) == Data("base".utf8))
        #expect(store.closeDocument(discardRecovery: true))
        let reopened = makeStore(FakeFileWatcher())
        defer { reopened.closeDocument(discardRecovery: true) }
        reopened.open(url)
        #expect(reopened.text == "base" && !reopened.isDirty)
    }

    @Test func keepingEditorVersionCancelsAnExternalReloadAwaitingItsViewport() async throws {
        let url = try makeTempDocument("base")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let watcher = FakeFileWatcher()
        let store = makeStore(watcher)
        defer { store.closeDocument(discardRecovery: true) }
        store.open(url)

        let theirs = Data("theirs".utf8)
        try theirs.write(to: url, options: .atomic)
        watcher.fire()
        try #require(await waitUntil { store.pendingExternalReload != nil })
        #expect(store.text == "base" && !store.isDirty)
        #expect(!store.save())
        try #require(store.hasExternalConflict)
        try await resolveDisplayedConflict(in: store, reloadingFromDisk: false)

        // A Read-mode viewport callback can arrive after the conflict is resolved.
        store.completeExternalReload(anchor: nil)
        #expect(store.pendingExternalReload == nil)
        #expect(!store.hasExternalConflict)
        #expect(store.text == "base" && store.isDirty)
        #expect(try Data(contentsOf: url) == theirs)
        #expect(store.save())
        #expect(!store.isDirty)
        #expect(try Data(contentsOf: url) == Data("base".utf8))
    }

    @Test func externalDeletionMarksDirtyAndExplicitSaveCanRecreate() async throws {
        let watcher = FakeFileWatcher()
        let url = try makeTempDocument("# Doc\n")
        let store = DocumentStore(saveLocationPicker: { _ in url }, fileWatcherFactory: { watcher })
        store.open(url)
        #expect(!store.isDirty)

        try FileManager.default.removeItem(at: url)
        watcher.fire()
        let marked = await waitUntil { store.isDirty }
        #expect(marked)
        #expect(store.text == "# Doc\n")

        #expect(store.save())
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(try String(contentsOf: url, encoding: .utf8) == "# Doc\n")
        #expect(!store.isDirty)
    }

    @Test(arguments: [false, true])
    func manualSavePreservesUnverifiableReplacement(isFIFO: Bool) throws {
        let watcher = FakeFileWatcher()
        let url = try makeTempDocument("Original")
        let directory = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recoveredURL = directory.appendingPathComponent("recovered.md")
        let repository = DocumentRecoveryRepository(directory: directory.appendingPathComponent("recovery"))
        var destination = url
        let store = DocumentStore(saveLocationPicker: { _ in destination }, fileWatcherFactory: { watcher },
                                  recoveryRepository: repository)
        defer { store.closeDocument(discardRecovery: true) }
        store.open(url)
        store.text = "Keep my edits"

        try FileManager.default.removeItem(at: url)
        if isFIFO {
            try #require(mkfifo(url.path, 0o600) == 0)
        } else {
            try Data("External contents".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o200], ofItemAtPath: url.path)
        }
        // No watcher notification has arrived. Even explicitly selecting the
        // original pathname must not replace an entry we cannot verify.
        #expect(!store.save())
        #expect(store.isDirty)
        #expect(store.alert != nil)
        #expect(try repository.load().first?.text == "Keep my edits")
        if isFIFO {
            var info = stat()
            #expect(lstat(url.path, &info) == 0)
            #expect(info.st_mode & S_IFMT == S_IFIFO)
        } else {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            #expect(try String(contentsOf: url, encoding: .utf8) == "External contents")
            try FileManager.default.setAttributes([.posixPermissions: 0o200], ofItemAtPath: url.path)
        }
        destination = recoveredURL
        #expect(store.save())
        #expect(try String(contentsOf: recoveredURL, encoding: .utf8) == "Keep my edits")
    }

    @Test func recreatingMissingFilePreservesNewOccupantWithSameBytes() throws {
        let watcher = FakeFileWatcher()
        let url = try makeTempDocument("Original")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = DocumentStore(saveLocationPicker: { _ in
            // The absent pathname becomes occupied while the save panel is
            // running. An identical fingerprint does not authorize this write.
            try! Data("Original".utf8).write(to: url)
            return url
        }, fileWatcherFactory: { watcher })
        defer { store.closeDocument(discardRecovery: true) }
        store.open(url)
        try FileManager.default.removeItem(at: url)
        store.text = "Keep my edits"

        #expect(!store.save())
        #expect(try String(contentsOf: url, encoding: .utf8) == "Original")
        #expect(store.text == "Keep my edits")
        #expect(store.isDirty)
    }
}

@MainActor
struct DispatchSourceFileWatcherTests {
    @Test func firesOnWriteAndStopsCleanly() async throws {
        let url = try makeTempDocument("# Doc\n")
        let watcher = DispatchSourceFileWatcher()
        var events = 0
        watcher.onEvent = { events += 1 }
        watcher.watch(url: url)

        try "# Doc\n\nchanged\n".write(to: url, atomically: true, encoding: .utf8)
        let fired = await waitUntil(timeout: 4) { events > 0 }
        #expect(fired)

        watcher.stop()
        let baseline = events
        try "# Doc\n\nchanged again\n".write(to: url, atomically: true, encoding: .utf8)
        await settle(0.8)
        #expect(events == baseline)
    }

    @Test func survivesAtomicReplacementAndKeepsWatching() async throws {
        let url = try makeTempDocument("# Doc\n")
        let watcher = DispatchSourceFileWatcher()
        var events = 0
        watcher.onEvent = { events += 1 }
        watcher.watch(url: url)

        // Atomic write replaces the inode (delete+rename on the old one).
        try "# Doc v2\n".write(to: url, atomically: true, encoding: .utf8)
        let firstFired = await waitUntil(timeout: 4) { events > 0 }
        #expect(firstFired)

        // The watcher must have re-armed on the new inode.
        let baseline = events
        try "# Doc v3\n".write(to: url, atomically: true, encoding: .utf8)
        let secondFired = await waitUntil(timeout: 4) { events > baseline }
        #expect(secondFired)
        watcher.stop()
    }
}

extension DocumentFileFingerprintTests {
    @Test func cancelMissingIdentityAndIOAreDistinct() async throws {
        let file = try makeTempDocument("")
        let directory = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let canceled = Task {
            while !Task.isCancelled { await Task.yield() }
            _ = try DocumentFileFingerprint.read(at: file)
        }
        canceled.cancel()
        await #expect(throws: CancellationError.self) { try await canceled.value }

        let reference = try DocumentCopyFileReference.open(at: file)
        let alias = directory.appendingPathComponent("alias.md")
        try FileManager.default.linkItem(at: file, to: alias)
        #expect(throws: DocumentFileAccessError.identityChanged) {
            try DocumentFileFingerprint.read(at: file, reference: reference)
        }
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.removeItem(at: file)
        #expect(throws: DocumentFileAccessError.missing) { try DocumentFileFingerprint.read(at: file) }
        try Data("Unreadable".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o200], ofItemAtPath: file.path)
        #expect(throws: DocumentFileAccessError.io(EACCES)) { try DocumentFileFingerprint.read(at: file) }
        #expect(DocumentFileAccessError.system(EIO) == .io(EIO))
        #expect(DocumentFileAccessError.system(EWOULDBLOCK) == .busy)
        try FileManager.default.removeItem(at: file)
        try #require(mkfifo(file.path, 0o600) == 0)
        #expect(throws: DocumentFileAccessError.identityChanged) { try DocumentFileFingerprint.read(at: file) }
    }
}

@MainActor
private final class MemoryExternalRecovery: DocumentRecoveryWriting {
    private(set) var records: [UUID: DocumentRecoverySnapshot] = [:]
    private(set) var writes = 0
    private(set) var removes = 0
    var failRemoval = false

    func write(_ snapshot: DocumentRecoverySnapshot) {
        writes += 1
        records[snapshot.id] = snapshot
    }

    func remove(_ id: UUID) throws {
        removes += 1
        if failRemoval { throw DocumentFileAccessError.io(EACCES) }
        records.removeValue(forKey: id)
    }
}

@MainActor
private final class MemoryExternalBacking {
    typealias Completion = @MainActor (Result<DocumentStore.WatchedVersion, Error>) -> Void

    struct Calls: Equatable {
        var locations = 0
        var reloads = 0
        var identities = 0
        var dates = 0
        var backingChanges = 0
        var saves = 0
        var pickers = 0
    }

    struct Timer {
        let delay: TimeInterval
        let task: Task<Void, Never>
        let fire: @MainActor () -> Void
    }

    let url = URL(fileURLWithPath: "/md2-memory/document.md")
    private let identityTemplate: DocumentFileIdentity
    private(set) var calls = Calls()
    private(set) var observations: [Completion] = []
    private(set) var timers: [Timer] = []
    var expectedSaveAttempts = 0
    lazy var location: Result<URL, Error> = .success(url)
    let original = MarkdownFileFormat.Encoding.utf8.bom + Data("Original\r\nBody\r\n".utf8)
    lazy var data: Data = original
    var date = Date(timeIntervalSince1970: 10)
    var inode: ino_t = 1

    init() throws {
        // Optional Codable fields permit a synthetic identity without a live file.
        identityTemplate = try JSONDecoder().decode(DocumentFileIdentity.self, from: Data("{}".utf8))
    }

    var version: DocumentStore.WatchedVersion {
        var file = stat()
        file.st_dev = 1
        file.st_ino = inode
        let fingerprint = DocumentFileFingerprint(modificationDate: date, contentHash: DocumentFileFingerprint.hash(of: data))
        return DocumentStore.WatchedVersion(fingerprint: fingerprint, identity: DocumentCopyFileIdentity(file))
    }

    func change(_ text: String) {
        data = Data(text.utf8)
        date = date.addingTimeInterval(1)
    }

    var io: DocumentStore.ExternalChangeIO {
        DocumentStore.ExternalChangeIO(
            resolveLocation: { _ in
                self.calls.locations += 1
                return try self.location.get()
            },
            observe: { _, completion in self.observations.append(completion) },
            readReload: { _ in
                self.calls.reloads += 1
                let version = self.version
                return (.init(identity: version.identity, contentHash: version.fingerprint.contentHash), self.data)
            },
            makeIdentity: { _ in
                self.calls.identities += 1
                var identity = self.identityTemplate
                identity.bookmark = Data(String(self.calls.identities).utf8)
                return identity
            },
            modificationDate: { _ in
                self.calls.dates += 1
                return self.date
            },
            scheduleAutosave: { delay, fire in
                let task = Task<Void, Never> {}
                self.timers.append(Timer(delay: delay, task: task, fire: fire))
                return task
            },
            attemptAutosave: {
                self.calls.saves += 1
                if self.calls.saves > self.expectedSaveAttempts {
                    Issue.record("Unexpected user-document save attempt")
                }
            }
        )
    }

    func pickSaveLocation() -> URL? {
        calls.pickers += 1
        Issue.record("Unexpected save location picker")
        return nil
    }

    func reportBackingChange() { calls.backingChanges += 1 }

    func deliver(_ index: Int, _ result: Result<DocumentStore.WatchedVersion, Error>) throws {
        try #require(observations.indices.contains(index))
        observations[index](result)
    }
}

@MainActor
private final class ExternalChangeMemoryFixture {
    struct Effects: Equatable {
        let io: MemoryExternalBacking.Calls
        let observations: Int
        let watchBinds: Int
        let watchStops: Int
        let recoveryWrites: Int
        let recoveryRemoves: Int
        let timers: Int
    }

    struct State: Equatable {
        let text: String
        let format: MarkdownFileFormat
        let fingerprint: DocumentFileFingerprint?
        let documentID: UUID
        let url: URL?
        let dirty: Bool
        let missing: Bool
        let conflict: Bool
        let conflictPrompt: UUID?
        let requestID: UUID?
        let comparedDisk: ExternalConflictComparison.DiskVersion?
        let editorAnchor: ViewportAnchor?
        let previewAnchor: ViewportAnchor?
        let alert: UUID?
        let canUndo: Bool
        let recoveryID: UUID
        let recoveryUpdate: Date?

        @MainActor
        init(_ store: DocumentStore, snapshot: DocumentRecoverySnapshot?) {
            text = store.text
            format = store.fileFormat
            fingerprint = store.lastKnownFingerprint
            documentID = store.documentIdentity
            url = store.fileURL
            dirty = store.isDirty
            missing = store.backingFileMissing
            conflict = store.hasExternalConflict
            conflictPrompt = store.externalConflictRequest?.id
            requestID = store.pendingExternalReload
            comparedDisk = store.pendingConflictReload?.disk
            editorAnchor = store.editorJumpAnchor
            previewAnchor = store.previewJumpAnchor
            alert = store.alert?.id
            canUndo = store.undoManager.canUndo
            recoveryID = store.recoveryID
            recoveryUpdate = snapshot?.updatedAt
        }
    }

    let files: MemoryExternalBacking
    let recovery: MemoryExternalRecovery
    let watcher: FakeFileWatcher
    let store: DocumentStore

    init(autosaveDelay: TimeInterval = 5, maximumAutosaveDelay: TimeInterval = 30) throws {
        let files = try MemoryExternalBacking()
        let recovery = MemoryExternalRecovery()
        let watcher = FakeFileWatcher()
        self.files = files
        self.recovery = recovery
        self.watcher = watcher
        store = DocumentStore(saveLocationPicker: { _ in files.pickSaveLocation() },
                              fileWatcherFactory: { watcher }, recoveryRepository: recovery,
                              autosaveDelay: autosaveDelay, maximumAutosaveDelay: maximumAutosaveDelay,
                              externalChangeIO: files.io)
        store.installInMemoryBacking(at: files.url, data: files.original, fingerprint: files.version.fingerprint)
        store.onRemoteImageBackingChanged = { files.reportBackingChange() }
    }

    var snapshot: DocumentRecoverySnapshot? { recovery.records[store.recoveryID] }
    var state: State { State(store, snapshot: snapshot) }
    var effects: Effects {
        Effects(io: files.calls, observations: files.observations.count, watchBinds: watcher.watchedURLs.count,
                watchStops: watcher.stopCount, recoveryWrites: recovery.writes, recoveryRemoves: recovery.removes,
                timers: files.timers.count)
    }

    func seedUndo() {
        store.undoManager.beginUndoGrouping()
        store.undoManager.registerUndo(withTarget: files) { _ in }
        store.undoManager.endUndoGrouping()
    }

    func startObservation() throws -> Int {
        let index = files.observations.count
        watcher.fire()
        try #require(files.observations.count == index + 1)
        return index
    }

    func observeChange(_ text: String) throws {
        files.change(text)
        let index = try startObservation()
        try files.deliver(index, .success(files.version))
    }

    func requestReload(_ text: String = "Disk update\n") throws -> UUID {
        try observeChange(text)
        return try #require(store.pendingExternalReload)
    }

    func approveReload(_ text: String = "Approved disk update\n") throws -> UUID {
        store.text = "User draft"
        try observeChange(text)
        try #require(store.hasExternalConflict)
        let approved = try store.resolveInMemoryConflict(reloadingFromDisk: true)
        try #require(approved)
        return try #require(store.pendingExternalReload)
    }
}

@MainActor
struct ExternalReloadLifecycleTests {
    private let anchor = ViewportAnchor(sourceLine: 2, scrollFraction: 0.5)

    @Test(arguments: [false, true])
    func successfulCloseIgnoresLateReloadAndOldWatcher(discardRecovery: Bool) throws {
        let fixture = try ExternalChangeMemoryFixture()
        let store = fixture.store
        let request = try fixture.requestReload()
        let oldWatcherEvent = try #require(fixture.watcher.onEvent)
        store.editorJumpAnchor = anchor
        store.previewJumpAnchor = ViewportAnchor(sourceLine: 1, scrollFraction: 0)
        fixture.seedUndo()
        try #require(store.undoManager.canUndo)
        try #require(fixture.snapshot != nil)

        try #require(store.closeDocument(discardRecovery: discardRecovery))
        #expect(fixture.watcher.onEvent == nil)
        #expect(store.pendingExternalReload == nil)
        #expect(store.pendingConflictReload == nil)
        #expect((fixture.snapshot == nil) == discardRecovery)
        let closed = fixture.state
        let effects = fixture.effects

        store.completeExternalReload(requestID: request, anchor: nil)
        store.completeExternalReload(requestID: request, anchor: ViewportAnchor(sourceLine: 3, scrollFraction: 1))
        oldWatcherEvent()

        #expect(fixture.state == closed)
        #expect(fixture.effects == effects)
    }

    @Test(arguments: [false, true])
    func successfulCloseDiscardsPendingConflictConsent(discardRecovery: Bool) throws {
        let fixture = try ExternalChangeMemoryFixture()
        let store = fixture.store
        let request = try fixture.approveReload()
        try #require(store.pendingConflictReload != nil)
        try #require(fixture.snapshot?.text == "User draft")

        try #require(store.closeDocument(discardRecovery: discardRecovery))
        #expect(store.pendingConflictReload == nil)
        #expect(store.pendingExternalReload == nil)
        #expect(store.hasExternalConflict)
        #expect(store.text == "User draft")
        #expect((fixture.snapshot == nil) == discardRecovery)
        let state = fixture.state
        let effects = fixture.effects

        store.completeExternalReload(requestID: request, anchor: anchor)
        #expect(fixture.state == state)
        #expect(fixture.effects == effects)
    }

    @Test(arguments: [false, true])
    func unsuccessfulCloseKeepsConsentAndWatcher(removeFails: Bool) throws {
        let fixture = try ExternalChangeMemoryFixture()
        let store = fixture.store
        defer { store.closeDocument(discardRecovery: false) }
        let request = try fixture.approveReload()
        let compared = try #require(store.pendingConflictReload)
        let before = fixture.effects
        if removeFails {
            fixture.recovery.failRemoval = true
            #expect(!store.closeDocument(discardRecovery: true))
            #expect(store.alert != nil)
            #expect(fixture.effects.recoveryRemoves == before.recoveryRemoves + 1)
        }
        // Canceling at the prompt leaves the Store untouched.
        #expect(store.pendingExternalReload == request)
        #expect(store.pendingConflictReload?.disk == compared.disk)
        #expect(fixture.watcher.onEvent != nil)
        #expect(fixture.effects.watchStops == before.watchStops)
        #expect(fixture.effects.recoveryWrites == before.recoveryWrites)
        #expect(fixture.snapshot?.text == "User draft")

        store.completeExternalReload(requestID: request, anchor: anchor)
        #expect(store.text == "Approved disk update\n")
        #expect(store.previewJumpAnchor == anchor)
        #expect(!store.isDirty)
        let after = fixture.effects
        #expect(after.io.reloads == before.io.reloads + 1)
        #expect(after.watchBinds == before.watchBinds + 1)
        #expect(after.recoveryWrites == before.recoveryWrites + 1)
        store.completeExternalReload(requestID: request, anchor: nil)
        #expect(fixture.effects == after)
    }

    @Test(arguments: [false, true])
    func validReloadPreservesDocumentAndConsumesRequestOnce(useAnchor: Bool) throws {
        let fixture = try ExternalChangeMemoryFixture()
        let store = fixture.store
        defer { store.closeDocument(discardRecovery: false) }
        let originalID = store.documentIdentity
        let recoveryID = store.recoveryID
        #expect(store.fileFormat.hasBOM)
        let request = try fixture.requestReload()
        fixture.seedUndo()
        try #require(store.undoManager.canUndo)
        let before = fixture.effects
        let captured = useAnchor ? anchor : nil

        store.completeExternalReload(requestID: request, anchor: captured)

        #expect(store.text == "Disk update\n")
        #expect(store.fileFormat == MarkdownFileFormat())
        #expect(store.lastKnownFingerprint == fixture.files.version.fingerprint)
        #expect(store.documentIdentity == originalID)
        #expect(store.recoveryID == recoveryID)
        #expect(store.pendingExternalReload == nil)
        #expect(store.pendingConflictReload == nil)
        #expect(!store.isDirty && !store.hasExternalConflict && !store.backingFileMissing)
        #expect(store.editorJumpAnchor == captured && store.previewJumpAnchor == captured)
        #expect(!store.undoManager.canUndo)
        let snapshot = try #require(fixture.snapshot)
        #expect(snapshot.text == store.text && !snapshot.isDirty && snapshot.format == store.fileFormat)
        #expect(snapshot.fingerprint == store.lastKnownFingerprint && snapshot.requiresConflictReview == nil)
        let after = fixture.effects
        #expect(after.io.locations == before.io.locations + 1)
        #expect(after.io.reloads == before.io.reloads + 1)
        #expect(after.io.saves == 0 && after.io.pickers == 0)
        #expect(after.watchBinds == before.watchBinds + 1)
        #expect(after.recoveryWrites == before.recoveryWrites + 1)
        let state = fixture.state
        store.completeExternalReload(requestID: request, anchor: useAnchor ? nil : anchor)
        #expect(fixture.effects == after)
        #expect(fixture.state == state)
    }

    @Test func newInputDuringAnchorCaptureKeepsDraftAndUndo() throws {
        let fixture = try ExternalChangeMemoryFixture()
        let store = fixture.store
        defer { store.closeDocument(discardRecovery: false) }
        let request = try fixture.requestReload()
        store.text = "Typed while capturing"
        fixture.seedUndo()
        let before = fixture.effects
        let fingerprint = store.lastKnownFingerprint

        store.completeExternalReload(requestID: request, anchor: anchor)

        #expect(store.text == "Typed while capturing")
        #expect(store.isDirty && store.hasExternalConflict && store.externalConflictRequest != nil)
        #expect(store.undoManager.canUndo)
        #expect(store.lastKnownFingerprint == fingerprint)
        #expect(store.editorJumpAnchor == nil && store.previewJumpAnchor == nil)
        #expect(fixture.effects.watchBinds == before.watchBinds)
        #expect(fixture.effects.recoveryWrites == before.recoveryWrites + 1)
        #expect(fixture.snapshot?.text == store.text)
    }

    @Test(arguments: [false, true])
    func expiredComparisonNeedsNewConsentAndCannotConsumeNewRequest(identityOnly: Bool) throws {
        let fixture = try ExternalChangeMemoryFixture()
        let store = fixture.store
        defer { store.closeDocument(discardRecovery: false) }
        let old = try fixture.approveReload()
        fixture.seedUndo()
        if identityOnly {
            fixture.files.inode += 1
        } else {
            fixture.files.change("New disk version\n")
        }
        let before = fixture.effects

        store.completeExternalReload(requestID: old, anchor: anchor)
        #expect(store.text == "User draft")
        #expect(store.undoManager.canUndo && store.hasExternalConflict && store.isDirty)
        #expect(store.externalConflictRequest != nil)
        #expect(store.pendingExternalReload == nil && store.pendingConflictReload == nil)
        #expect(fixture.effects.watchBinds == before.watchBinds)
        #expect(fixture.effects.io.reloads == before.io.reloads + 1)

        let approved = try store.resolveInMemoryConflict(reloadingFromDisk: true)
        try #require(approved)
        let next = try #require(store.pendingExternalReload)
        #expect(next != old)
        let pending = fixture.state
        let afterReview = fixture.effects
        store.completeExternalReload(requestID: old, anchor: ViewportAnchor(sourceLine: 1, scrollFraction: 0))
        #expect(fixture.effects == afterReview)
        #expect(fixture.state == pending)
        store.completeExternalReload(requestID: next, anchor: anchor)
        #expect(store.text == (identityOnly ? "Approved disk update\n" : "New disk version\n"))
        #expect(!store.isDirty && !store.hasExternalConflict)
        #expect(store.editorJumpAnchor == anchor && store.previewJumpAnchor == anchor)
        #expect(fixture.effects.watchBinds == afterReview.watchBinds + 1)
    }

    @Test func keepingEditorVersionRevokesEarlierReload() throws {
        let fixture = try ExternalChangeMemoryFixture()
        let store = fixture.store
        defer { store.closeDocument(discardRecovery: false) }
        let old = try fixture.requestReload()
        store.text = "Keep this draft"
        try fixture.observeChange("Disk changed again\n")
        let kept = try store.resolveInMemoryConflict(reloadingFromDisk: false)
        try #require(kept)
        #expect(store.pendingExternalReload == nil && store.pendingConflictReload == nil)
        #expect(store.text == "Keep this draft" && store.isDirty && !store.hasExternalConflict)
        let state = fixture.state
        let effects = fixture.effects

        store.completeExternalReload(requestID: old, anchor: anchor)
        #expect(fixture.state == state)
        #expect(fixture.effects == effects)
        #expect(fixture.snapshot?.text == "Keep this draft")
        #expect(fixture.snapshot?.requiresConflictReview == true)
    }
}

@MainActor
struct ExternalObservationOrderingTests {
    @Test(arguments: [false, true])
    func watcherMissingSupersedesInFlightRead(withDraft: Bool) throws {
        let fixture = try ExternalChangeMemoryFixture()
        let store = fixture.store
        defer { store.closeDocument(discardRecovery: false) }
        if withDraft { store.text = "Unwritten draft" }
        let initial = fixture.state
        let originalIdentity = try #require(fixture.snapshot?.identity?.bookmark)
        fixture.files.date = fixture.files.date.addingTimeInterval(1)
        let oldResult = fixture.files.version
        let observation = try fixture.startObservation()
        let before = fixture.effects

        fixture.files.location = .failure(DocumentFileAccessError.missing)
        fixture.watcher.fire()

        let missing = fixture.state
        let effects = fixture.effects
        #expect(store.backingFileMissing && store.isDirty && !store.hasExternalConflict)
        #expect(missing.text == initial.text && missing.format == initial.format)
        #expect(missing.fingerprint == initial.fingerprint && missing.documentID == initial.documentID)
        #expect(missing.recoveryID == initial.recoveryID && missing.url == initial.url)
        #expect(effects.io.locations == before.io.locations + 1)
        #expect(effects.observations == before.observations)
        #expect(effects.recoveryWrites == before.recoveryWrites + 1)
        let snapshot = try #require(fixture.snapshot)
        #expect(snapshot.text == initial.text && snapshot.isDirty && snapshot.format == initial.format)
        #expect(snapshot.fingerprint == initial.fingerprint && snapshot.identity?.bookmark == originalIdentity)
        #expect(snapshot.requiresConflictReview == nil && snapshot.id == initial.recoveryID)

        try fixture.files.deliver(observation, .success(oldResult))
        try fixture.files.deliver(observation, .success(oldResult))
        #expect(fixture.state == missing)
        #expect(fixture.effects == effects)
    }

    @Test func directMissingSupersedesStaleSuccessesAndErrors() throws {
        enum OldResult: CaseIterable {
            case sameHash, differentHash, contentChanged, missing, identityChanged

            @MainActor
            func value(_ files: MemoryExternalBacking) -> Result<DocumentStore.WatchedVersion, Error> {
                switch self {
                case .sameHash:
                    files.date = files.date.addingTimeInterval(1)
                    return .success(files.version)
                case .differentHash:
                    files.change("Old external bytes")
                    return .success(files.version)
                case .contentChanged: return .failure(DocumentFileAccessError.contentChanged)
                case .missing: return .failure(DocumentFileAccessError.missing)
                case .identityChanged: return .failure(DocumentFileAccessError.identityChanged)
                }
            }
        }

        for variant in OldResult.allCases {
            let fixture = try ExternalChangeMemoryFixture()
            let store = fixture.store
            defer { store.closeDocument(discardRecovery: false) }
            let initial = fixture.state
            let index = try fixture.startObservation()
            let result = variant.value(fixture.files)
            let before = fixture.effects
            fixture.files.location = .failure(DocumentFileAccessError.missing)
            try #require(store.refreshFileLocation() != nil)
            #expect(store.backingFileMissing && store.isDirty)
            #expect(store.lastKnownFingerprint == initial.fingerprint)
            #expect(fixture.effects.recoveryWrites == before.recoveryWrites + 1)
            #expect(fixture.effects.observations == before.observations)
            let missing = fixture.state
            let effects = fixture.effects

            try fixture.files.deliver(index, result)
            try fixture.files.deliver(index, result)
            #expect(fixture.state == missing)
            #expect(fixture.effects == effects)
            #expect(fixture.snapshot?.text == initial.text && fixture.snapshot?.isDirty == true)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func onlyNewestObservationCommitsOnce(newerFirst: Bool, changedBytes: Bool) throws {
        let fixture = try ExternalChangeMemoryFixture()
        let store = fixture.store
        defer { store.closeDocument(discardRecovery: false) }
        let older = try fixture.startObservation()
        let newer = try fixture.startObservation()
        let initial = fixture.state
        let before = fixture.effects
        if changedBytes { fixture.files.change("Latest bytes\n") }
        else { fixture.files.date = fixture.files.date.addingTimeInterval(1) }
        let latest = fixture.files.version

        if !newerFirst {
            try fixture.files.deliver(older, .failure(DocumentFileAccessError.missing))
            #expect(fixture.state == initial)
            #expect(fixture.effects == before)
        }
        try fixture.files.deliver(newer, .success(latest))
        #expect(!store.hasExternalConflict && !store.isDirty)
        #expect(store.text == initial.text && store.fileFormat == initial.format)
        #expect((store.pendingExternalReload != nil) == changedBytes)
        #expect(store.lastKnownFingerprint == (changedBytes ? initial.fingerprint : latest.fingerprint))
        #expect(fixture.effects.io.identities == before.io.identities + (changedBytes ? 0 : 1))
        #expect(fixture.effects.recoveryWrites == before.recoveryWrites)
        #expect(fixture.effects.watchBinds == before.watchBinds)
        let newest = fixture.state
        let effects = fixture.effects
        if newerFirst { try fixture.files.deliver(older, .failure(DocumentFileAccessError.missing)) }
        try fixture.files.deliver(newer, .success(latest))

        #expect(fixture.state == newest)
        #expect(fixture.effects == effects)
    }

    @Test func currentMissingReadOnlyRechecksLocationOnce() throws {
        let fixture = try ExternalChangeMemoryFixture()
        let store = fixture.store
        defer { store.closeDocument(discardRecovery: false) }
        let index = try fixture.startObservation()
        let state = fixture.state
        let before = fixture.effects
        // The current file still verifies at its original URL and fingerprint.
        try fixture.files.deliver(index, .failure(DocumentFileAccessError.missing))
        #expect(fixture.state == state)
        #expect(fixture.effects.io.locations == before.io.locations + 1)
        let effects = fixture.effects
        try fixture.files.deliver(index, .failure(DocumentFileAccessError.missing))
        #expect(fixture.effects == effects)
        #expect(fixture.state == state)
    }

    @Test func successfulLocationRecheckDoesNotReviveAnInvalidatedRead() throws {
        let fixture = try ExternalChangeMemoryFixture()
        let store = fixture.store
        defer { store.closeDocument(discardRecovery: false) }
        store.text = "Preserve this draft"
        let index = try fixture.startObservation()
        fixture.files.date = fixture.files.date.addingTimeInterval(1)
        let stale = fixture.files.version
        let original = fixture.state
        fixture.files.location = .failure(DocumentFileAccessError.missing)
        store.refreshFileLocation()
        #expect(store.backingFileMissing && store.isDirty)
        fixture.files.location = .success(fixture.files.url)
        let verified = try #require(store.refreshFileLocation()).get()
        #expect(verified == original.url)
        #expect(!store.backingFileMissing && store.isDirty)
        #expect(store.lastKnownFingerprint == original.fingerprint)
        let fresh = fixture.state
        let effects = fixture.effects

        try fixture.files.deliver(index, .success(stale))
        #expect(fixture.state == fresh)
        #expect(fixture.effects == effects)
        try fixture.observeChange("New file contents\n")
        #expect(store.hasExternalConflict && store.isDirty && store.externalConflictRequest != nil)
        #expect(store.text == original.text)
        #expect(store.lastKnownFingerprint == original.fingerprint)
        #expect(fixture.effects.recoveryWrites == effects.recoveryWrites + 1)
    }

    @Test(arguments: [false, true])
    func missingDiscardsEarlierReloadAndApproval(withConsent: Bool) throws {
        let fixture = try ExternalChangeMemoryFixture()
        let store = fixture.store
        defer { store.closeDocument(discardRecovery: false) }
        let old = withConsent ? try fixture.approveReload() : try fixture.requestReload()
        #expect((store.pendingConflictReload != nil) == withConsent)
        fixture.files.location = .failure(DocumentFileAccessError.missing)
        store.refreshFileLocation()
        #expect(store.pendingExternalReload == nil && store.pendingConflictReload == nil)
        #expect(store.backingFileMissing && store.isDirty)
        #expect(store.hasExternalConflict == withConsent)
        let state = fixture.state
        let effects = fixture.effects
        let anchor = ViewportAnchor(sourceLine: 2, scrollFraction: 0.5)

        store.completeExternalReload(requestID: old, anchor: anchor)
        #expect(fixture.state == state)
        #expect(fixture.effects == effects)
        #expect(fixture.snapshot?.text == state.text && fixture.snapshot?.isDirty == true)
    }

    @Test func missingCancelsCapturedAutosaveAndNewDraftRemainsRecoverable() throws {
        let fixture = try ExternalChangeMemoryFixture()
        let store = fixture.store
        defer { store.closeDocument(discardRecovery: false) }
        store.text = "First draft"
        let timers = fixture.files.timers
        try #require(timers.count == 2)
        #expect(timers.allSatisfy { !$0.task.isCancelled })
        fixture.files.location = .failure(DocumentFileAccessError.missing)
        store.refreshFileLocation()
        #expect(timers.allSatisfy { $0.task.isCancelled })
        let afterMissing = fixture.effects

        store.text = "Newest recovery draft"
        for timer in timers { timer.fire() }
        #expect(store.autosaveExecutionID == nil)
        #expect(fixture.effects == afterMissing)
        #expect(fixture.effects.io.saves == 0 && fixture.effects.io.pickers == 0)
        #expect(fixture.snapshot?.text == "First draft")
        try #require(store.persistRecoveryNow())
        #expect(fixture.effects.recoveryWrites == afterMissing.recoveryWrites + 1)
        let snapshot = try #require(fixture.snapshot)
        #expect(snapshot.text == "Newest recovery draft" && snapshot.isDirty)
        #expect(snapshot.format == store.fileFormat && snapshot.fingerprint == store.lastKnownFingerprint)
        #expect(snapshot.requiresConflictReview == nil && snapshot.id == store.recoveryID)
    }

    @Test func onlyTheLatestAutosaveIdleTimerCanStartAnAttempt() async throws {
        let fixture = try ExternalChangeMemoryFixture(autosaveDelay: 0.04)
        let store = fixture.store
        fixture.files.expectedSaveAttempts = 1
        defer { store.closeDocument(discardRecovery: true) }
        #expect(fixture.files.timers.isEmpty)
        store.text = "First draft"
        store.text = "Second draft"
        let timers = fixture.files.timers
        try #require(timers.map(\.delay) == [0.04, 30, 0.04])
        #expect(timers[0].task.isCancelled && !timers[1].task.isCancelled && !timers[2].task.isCancelled)
        timers[0].fire()
        #expect(store.autosaveExecutionID == nil && fixture.files.calls.saves == 0)
        timers[2].fire()
        let execution = try #require(store.autosaveExecutionID)
        #expect(timers[1].task.isCancelled)
        timers[1].fire()
        #expect(store.autosaveExecutionID == execution)
        try #require(await waitUntil { fixture.files.calls.saves == 1 && store.autosaveExecutionID == nil })
        #expect(fixture.files.calls.pickers == 0)
    }

    @Test func ongoingEditsKeepTheOriginalAutosaveDeadlineAndDeliverOneAttempt() async throws {
        let fixture = try ExternalChangeMemoryFixture(autosaveDelay: 0.08, maximumAutosaveDelay: 0.16)
        let store = fixture.store
        fixture.files.expectedSaveAttempts = 1
        defer { store.closeDocument(discardRecovery: true) }
        store.text = "First draft"
        store.text += "."
        store.text += "."
        let timers = fixture.files.timers
        try #require(timers.map(\.delay) == [0.08, 0.16, 0.08, 0.08])
        #expect(timers[0].task.isCancelled && timers[2].task.isCancelled)
        #expect(!timers[1].task.isCancelled && !timers[3].task.isCancelled)
        timers[0].fire()
        timers[2].fire()
        #expect(store.autosaveExecutionID == nil && fixture.files.calls.saves == 0)

        timers[1].fire()
        let execution = try #require(store.autosaveExecutionID)
        #expect(timers[3].task.isCancelled)
        timers[3].fire()
        timers[1].fire()
        #expect(store.autosaveExecutionID == execution)
        try #require(await waitUntil { fixture.files.calls.saves == 1 && store.autosaveExecutionID == nil })
        #expect(fixture.files.calls.pickers == 0)
    }

    @Test func temporaryLocationFailuresKeepExistingStateAndOldBindingIsIgnored() throws {
        let fixture = try ExternalChangeMemoryFixture()
        let store = fixture.store
        defer { store.closeDocument(discardRecovery: false) }
        let initial = fixture.state
        let failures: [Error] = [DocumentFileAccessError.busy, DocumentFileAccessError.io(EACCES),
                                 CancellationError(), DocumentFileAccessError.identityChanged]
        let initialEffects = fixture.effects
        for error in failures {
            fixture.files.location = .failure(error)
            guard case .failure? = store.refreshFileLocation() else {
                Issue.record("Expected a temporary location failure")
                return
            }
            #expect(fixture.state == initial)
        }
        #expect(fixture.effects.io.locations == initialEffects.io.locations + failures.count)
        #expect(fixture.effects.recoveryWrites == initialEffects.recoveryWrites)
        fixture.files.location = .success(fixture.files.url)
        let staleBinding = try #require(fixture.watcher.onEvent)
        let staleObservation = try fixture.startObservation()
        let newURL = fixture.files.url.deletingLastPathComponent().appendingPathComponent("moved.md")
        fixture.files.location = .success(newURL)
        let refreshed = try store.refreshFileLocation()?.get()
        try #require(refreshed == newURL)
        #expect(fixture.watcher.watchedURLs == [fixture.files.url, newURL])
        let moved = fixture.state
        let effects = fixture.effects

        staleBinding()
        try fixture.files.deliver(staleObservation, .failure(DocumentFileAccessError.missing))
        #expect(fixture.state == moved)
        #expect(fixture.effects == effects)
    }

    @Test func editDuringCurrentReadTriggersConflictInsteadOfDiscardingObservation() throws {
        let fixture = try ExternalChangeMemoryFixture()
        let store = fixture.store
        defer { store.closeDocument(discardRecovery: false) }
        let index = try fixture.startObservation()
        store.text = "Draft typed during read"
        fixture.files.change("External edit\n")
        let before = fixture.effects
        try fixture.files.deliver(index, .success(fixture.files.version))
        #expect(store.hasExternalConflict && store.externalConflictRequest != nil && store.isDirty)
        #expect(store.text == "Draft typed during read" && store.pendingExternalReload == nil)
        #expect(fixture.effects.watchBinds == before.watchBinds)
        #expect(fixture.effects.recoveryWrites == before.recoveryWrites + 1)
    }

    @Test func approvedDiskIdentityMismatchStillRequiresReview() throws {
        let fixture = try ExternalChangeMemoryFixture()
        let store = fixture.store
        defer { store.closeDocument(discardRecovery: false) }
        store.text = "Keep draft"
        try fixture.observeChange("Approved disk bytes\n")
        let kept = try store.resolveInMemoryConflict(reloadingFromDisk: false)
        try #require(kept)
        let fingerprint = store.lastKnownFingerprint
        #expect(!store.hasExternalConflict && store.isDirty)
        fixture.files.inode += 1
        let index = try fixture.startObservation()
        let before = fixture.effects
        try fixture.files.deliver(index, .success(fixture.files.version))
        #expect(store.hasExternalConflict && store.externalConflictRequest != nil)
        #expect(store.text == "Keep draft" && store.lastKnownFingerprint == fingerprint)
        #expect(fixture.effects.watchBinds == before.watchBinds)
        #expect(fixture.effects.recoveryWrites == before.recoveryWrites + 1)
        #expect(fixture.snapshot?.requiresConflictReview == true)
    }
}
