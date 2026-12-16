import Combine
import Darwin
import Foundation
import Testing
@testable import MD2App

@MainActor
private final class SaveTestWatcher: DocumentFileWatching {
    var onEvent: (() -> Void)?
    private(set) var url: URL?
    func watch(url: URL) { self.url = url }
    func stop() { url = nil }
}

enum SaveTestBinding: CaseIterable, Sendable {
    case ordinary, folder, copy, history
}

@MainActor
private struct SaveTestFixture {
    let directory: URL
    let source: URL
    let target: URL
    let original: Data
    let recovery: DocumentRecoveryRepository
    let history: DocumentHistoryRepository
    let store: DocumentStore
    let originalStore: DocumentStore?
    let watcher: SaveTestWatcher

    static func make(_ binding: SaveTestBinding, original: Data = Data("Base version\n".utf8),
                     idle: TimeInterval? = 0.04, deadline: TimeInterval? = 0.12,
                     realWatcher: Bool = false) async throws -> Self {
        let candidate = FileManager.default.temporaryDirectory.appendingPathComponent("save-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
        let root = try FolderIndex.authorize(candidate)
        let directory = root.url
        let source = directory.appendingPathComponent("source.md")
        let recovery = DocumentRecoveryRepository(directory: directory.appendingPathComponent("drafts"))
        let history = DocumentHistoryRepository(directory: directory.appendingPathComponent("history"))
        let watcher = SaveTestWatcher()
        try original.write(to: source)
        let watch: @MainActor () -> DocumentFileWatching = {
            if realWatcher { return DispatchSourceFileWatcher() }
            return watcher
        }
        let makeStore: @MainActor () -> DocumentStore = {
            if let idle, let deadline {
                return DocumentStore(fileWatcherFactory: watch, recoveryRepository: recovery, historyRepository: history,
                                     keepsLocalHistory: { true }, autosaveDelay: idle, maximumAutosaveDelay: deadline)
            }
            return DocumentStore(fileWatcherFactory: watch, recoveryRepository: recovery,
                                 historyRepository: history, keepsLocalHistory: { true })
        }
        let store: DocumentStore
        var originalStore: DocumentStore?
        switch binding {
        case .ordinary:
            store = makeStore()
            store.open(source)
        case .folder:
            store = makeStore()
            let opened = try FolderIndex.open(try #require(FolderIndex.scan(root).files.first), in: root)
            try store.openVerifiedFolderFile(opened, decoded: MarkdownFileDecoder.decode(opened.data))
        case .copy:
            let origin = makeStore()
            origin.open(source)
            originalStore = origin
            let localize: @MainActor @Sendable (L10nKey) -> String = { L10n.text($0, language: .english) }
            let receipt = try #require(await origin.copyFlow.create(from: origin, text: localize, chooseName: { _ in "copy.md" }))
            store = try #require(await origin.copyFlow.openCreatedCopy(receipt, from: origin, text: localize, makeStore: makeStore))
        case .history:
            let origin = makeStore()
            origin.open(source)
            originalStore = origin
            let browser = try DocumentHistoryFlow(store: origin)
            await browser.load()
            browser.select(try #require(browser.revisions.last))
            try #require(await wait(timeout: 3) { !browser.isLoading && browser.excerpt != nil })
            store = try #require(await browser.restore(named: "historical.md", makeStore: makeStore))
        }
        return Self(directory: directory, source: source, target: try #require(store.fileURL), original: original,
                    recovery: recovery, history: history, store: store, originalStore: originalStore, watcher: watcher)
    }

    func remove() {
        store.closeDocument(discardRecovery: true)
        originalStore?.closeDocument(discardRecovery: true)
        try? FileManager.default.removeItem(at: directory)
    }

    func overwrite(_ data: Data) throws {
        let handle = try FileHandle(forWritingTo: target)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: data)
    }

    static func wait(timeout: TimeInterval = 15, condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        repeat {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(15))
        } while ContinuousClock.now < deadline
        return condition()
    }
}

@MainActor
@Suite(.serialized)
struct DocumentSaveTransactionTests {
    enum Route: CaseIterable, Sendable { case manual, timer, termination }

    @Test(arguments: SaveTestBinding.allCases, Route.allCases)
    func stagedExternalEditAbortsEverySaveRoute(binding: SaveTestBinding, route: Route) async throws {
        let fixture = try await SaveTestFixture.make(binding, original: Data("Base version!\n".utf8))
        defer { fixture.remove() }
        let external = Data("External edit\n".utf8)
        let before = try DocumentStableRead.pathInfo(fixture.target, followingSymlink: false)
        var stages: [URL] = []
        var replaced = 0
        fixture.store.copySaveIO.writeTemporary = { data, temporary in
            try data.write(to: temporary)
            stages.append(temporary)
            try fixture.overwrite(external)
            // Restore mtime while retaining the same length and inode.
            let times = [before.st_atimespec, before.st_mtimespec]
            try #require(utimensat(AT_FDCWD, fixture.target.path, times, AT_SYMLINK_NOFOLLOW) == 0)
        }
        fixture.store.copySaveIO.replace = { _, _ in replaced += 1; Issue.record("A stale version reached publication") }
        fixture.store.text = "Editor draft\n"
        switch route {
        case .manual: #expect(!fixture.store.save())
        case .termination: #expect(fixture.store.prepareForTermination())
        case .timer: try #require(await SaveTestFixture.wait { fixture.store.hasExternalConflict })
        }
        #expect(stages.count == 1 && replaced == 0)
        #expect(stages.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        #expect(fixture.store.isDirty && fixture.store.hasExternalConflict)
        #expect(try Data(contentsOf: fixture.target) == external)
        let after = try DocumentStableRead.pathInfo(fixture.target, followingSymlink: false)
        #expect(DocumentCopyFileIdentity(before) == DocumentCopyFileIdentity(after))
        if fixture.source != fixture.target { #expect(try Data(contentsOf: fixture.source) == fixture.original) }
        #expect(try fixture.recovery.load().first { $0.id == fixture.store.recoveryID }?.text == "Editor draft\n")
        let browser = try DocumentHistoryFlow(store: fixture.store)
        await browser.load()
        #expect(browser.revisions.allSatisfy { $0.reason != .saved })
        if route == .termination {
            try FileManager.default.removeItem(at: fixture.recovery.directory)
            try Data("Unwritable journal path".utf8).write(to: fixture.recovery.directory)
            #expect(!fixture.store.prepareForTermination())
            #expect(try Data(contentsOf: fixture.target) == external)
        }
    }

    @Test(arguments: [false, true])
    func keepConsentDoesNotFollowSecondEditOrIdenticalReplacement(identical: Bool) async throws {
        let fixture = try await SaveTestFixture.make(.ordinary, idle: 30, deadline: 30)
        defer { fixture.remove() }
        fixture.store.text = "Pending"
        let theirs = Data("Other version".utf8)
        try fixture.overwrite(theirs)
        #expect(!fixture.store.save())
        try await resolveDisplayedConflict(in: fixture.store, reloadingFromDisk: false)
        if identical {
            try theirs.write(to: fixture.target, options: .atomic)
        } else {
            try fixture.overwrite(Data("More edits".utf8))
        }
        #expect(!fixture.store.save())
        #expect(fixture.store.isDirty && fixture.store.hasExternalConflict)
        #expect(try fixture.recovery.load().first?.requiresConflictReview == true)
        #expect(try Data(contentsOf: fixture.target) == (identical ? theirs : Data("More edits".utf8)))
    }

    @Test func restartRequiresFreshKeepConsentEvenWhenBytesMatch() async throws {
        let fixture = try await SaveTestFixture.make(.ordinary, idle: 30, deadline: 30)
        defer { fixture.remove() }
        fixture.store.text = "Pending"
        let theirs = Data("Other version".utf8)
        try fixture.overwrite(theirs)
        #expect(!fixture.store.save())
        try await resolveDisplayedConflict(in: fixture.store, reloadingFromDisk: false)
        let snapshot = try #require(fixture.recovery.load().first)
        let restored = DocumentStore(recoveryRepository: fixture.recovery, autosaveDelay: 0.02)
        defer { restored.closeDocument(discardRecovery: true) }
        restored.restore(snapshot)
        #expect(restored.hasExternalConflict && restored.isDirty)
        #expect(!restored.save() && !restored.backingFileMissing)
        #expect(try Data(contentsOf: fixture.target) == theirs)
    }

    @Test func vacantDestinationCollisionAndStaleParentNeverPublish() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("save-collision-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let selected = directory.appendingPathComponent("new.md")
        for move in [false, true] {
            let store = DocumentStore(saveLocationPicker: { _ in selected })
            defer { store.closeDocument(discardRecovery: true) }
            store.copySaveIO.writeTemporary = { data, temporary in
                try data.write(to: temporary)
                if move {
                    let moved = directory.appendingPathExtension("moved")
                    try FileManager.default.moveItem(at: directory, to: moved)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                    try FileManager.default.removeItem(at: moved)
                }
                try Data("Occupant".utf8).write(to: selected)
            }
            store.text = "New draft"
            #expect(!store.save() && store.isDirty && store.fileURL == nil)
            #expect(try String(contentsOf: selected, encoding: .utf8) == "Occupant")
            try FileManager.default.removeItem(at: selected)
        }
    }

    @Test func postCommitDriftCannotMarkCleanOrRollback() async throws {
        let fixture = try await SaveTestFixture.make(.ordinary)
        defer { fixture.remove() }
        fixture.store.copySaveIO.replace = { target, temporary in
            _ = try FileManager.default.replaceItemAt(target, withItemAt: temporary, backupItemName: nil)
            try fixture.overwrite(Data("After commit".utf8))
        }
        fixture.store.text = "Draft"
        #expect(!fixture.store.save() && fixture.store.isDirty && fixture.store.hasExternalConflict)
        #expect(try String(contentsOf: fixture.target, encoding: .utf8) == "After commit")
        #expect(try fixture.recovery.load().first?.requiresConflictReview == true)
    }

    @Test func cooperatingWritersCannotBothCommitBaseline() async throws {
        let fixture = try await SaveTestFixture.make(.ordinary)
        defer { fixture.remove() }
        let file = try FileHandle(forReadingFrom: fixture.target)
        defer { try? file.close() }
        try #require(flock(file.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        fixture.store.text = "Draft"
        #expect(!fixture.store.save() && fixture.store.isDirty)
        #expect(try Data(contentsOf: fixture.target) == fixture.original)
        try #require(flock(file.fileDescriptor, LOCK_UN) == 0)
        #expect(fixture.store.save())
        #expect(try String(contentsOf: fixture.target, encoding: .utf8) == "Draft")
    }
}

@MainActor
@Suite(.serialized)
struct DocumentAutosaveTests {
    @Test(arguments: SaveTestBinding.allCases, [false, true])
    func idleAndDeadlinePersistAllBindingsTwice(binding: SaveTestBinding, large: Bool) async throws {
        let initial = large ? String(repeating: "Base text\n", count: 8_000) : (binding == .history ? "Base text" : "")
        let fixture = try await SaveTestFixture.make(binding, original: Data(initial.utf8), idle: 0.08, deadline: 0.16)
        defer { fixture.remove() }
        let store = fixture.store
        try #require(store.fileURL == fixture.target && fixture.watcher.url == fixture.target && fixture.watcher.onEvent != nil)
        try #require(store.text.utf8.elementsEqual(initial.utf8) && !store.isDirty)
        try #require(store.lastKnownFingerprint?.contentHash == DocumentFileFingerprint.hash(of: fixture.original))
        try #require(store.alert == nil && !store.hasExternalConflict && !store.backingFileMissing)

        let stage = store.copySaveIO.writeTemporary
        let replace = store.copySaveIO.replace
        var attempts = 0
        var committed = 0
        var cleanTransitions = 0
        var firstStage: ContinuousClock.Instant?
        var firstAttempt: ContinuousClock.Instant?
        var firstPublication: ContinuousClock.Instant?
        var firstClean: ContinuousClock.Instant?
        let dirtyObservation = store.$isDirty.dropFirst().sink { dirty in
            if !dirty {
                cleanTransitions += 1
                if firstClean == nil { firstClean = .now }
            }
        }
        defer { dirtyObservation.cancel() }
        store.copySaveIO.writeTemporary = { data, staged in
            if firstStage == nil { firstStage = .now }
            try stage(data, staged)
        }
        store.copySaveIO.replace = { url, staged in
            #expect(!Task.isCancelled)
            attempts += 1
            if firstAttempt == nil { firstAttempt = .now }
            try replace(url, staged)
            committed += 1
            if firstPublication == nil { firstPublication = .now }
        }
        let edit = ContinuousClock.now
        store.text = initial + "First draft"
        try #require(store.isDirty)
        var polls = 0
        var firstEvaluation: ContinuousClock.Instant?
        var firstResumption: ContinuousClock.Instant?
        let saved = await SaveTestFixture.wait {
            polls += 1
            if polls == 1 { firstEvaluation = .now }
            if polls == 2 { firstResumption = .now }
            return attempts == 1 && committed == 1 && !store.isDirty
        }
        func elapsed(_ instant: ContinuousClock.Instant?) -> String {
            instant.map { String(describing: edit.duration(to: $0)) } ?? "none"
        }
        print("MD2_AUTOSAVE_FIRST binding=\(binding) large=\(large) ready=true firstEvaluation=\(elapsed(firstEvaluation))",
              "resumption=\(elapsed(firstResumption))",
              "stage=\(elapsed(firstStage)) attempt=\(elapsed(firstAttempt)) published=\(elapsed(firstPublication))",
              "clean=\(elapsed(firstClean)) polls=\(polls) attempts=\(attempts) committed=\(committed)",
              "dirty=\(store.isDirty) conflict=\(store.hasExternalConflict) missing=\(store.backingFileMissing)",
              "alert=\(store.alert != nil) executing=\(store.autosaveExecutionID != nil)")
        try #require(saved && cleanTransitions == 1)
        let milestones = [firstStage, firstAttempt, firstPublication, firstClean].compactMap { $0 }
        #expect(milestones.count == 4 && milestones == milestones.sorted())
        #expect(try String(contentsOf: fixture.target, encoding: .utf8) == store.text)
        store.text = initial + "Second draft"
        let started = ContinuousClock.now
        while attempts < 2, started.duration(to: .now) < .seconds(15) {
            try await Task.sleep(for: .milliseconds(20))
            if attempts == 1 { store.text += "." }
        }
        try #require(attempts == 2 && committed == 2 && cleanTransitions == 2 && !store.isDirty)
        #expect(try String(contentsOf: fixture.target, encoding: .utf8) == store.text)
    }

    @Test func failedFirstAutosavePublicationLeavesBackingAndRecoveryIntact() async throws {
        let fixture = try await SaveTestFixture.make(.ordinary, original: Data(), idle: 0.08, deadline: 0.16)
        defer { fixture.remove() }
        var attempts = 0
        fixture.store.copySaveIO.replace = { _, _ in
            attempts += 1
            throw DocumentFileAccessError.io(EIO)
        }
        fixture.store.text = "Unpublished draft"
        try #require(await SaveTestFixture.wait { fixture.store.alert != nil })
        #expect(attempts == 1 && fixture.store.isDirty && !fixture.store.hasExternalConflict)
        #expect(try Data(contentsOf: fixture.target).isEmpty)
        let snapshot = try #require(try fixture.recovery.load().first { $0.id == fixture.store.recoveryID })
        #expect(snapshot.isDirty && snapshot.text == "Unpublished draft")
    }

    @Test func realDefaultTimersSavePinnedDocuments() async throws {
        let idle = try await SaveTestFixture.make(.folder, idle: nil, deadline: nil, realWatcher: true)
        defer { idle.remove() }
        let deadline = try await SaveTestFixture.make(.copy, idle: nil, deadline: nil, realWatcher: true)
        defer { deadline.remove() }
        let start = ContinuousClock.now
        idle.store.text = "Idle draft"
        deadline.store.text = "Continuously edited draft"
        var idleElapsed: Duration?
        while start.duration(to: .now) < .seconds(34), deadline.store.isDirty {
            if !idle.store.isDirty, idleElapsed == nil { idleElapsed = start.duration(to: .now) }
            try await Task.sleep(for: .seconds(2))
            if start.duration(to: .now) < .seconds(30), deadline.store.isDirty {
                deadline.store.text += "."
            }
        }
        let elapsed = start.duration(to: .now)
        print("Default timer observations: idle \(String(describing: idleElapsed)), deadline \(elapsed)")
        #expect(idleElapsed.map { $0 >= .seconds(5) && $0 < .seconds(10) } == true)
        #expect(elapsed >= .seconds(30) && elapsed < .seconds(34))
        #expect(!deadline.store.isDirty)
        #expect(try String(contentsOf: idle.target, encoding: .utf8) == idle.store.text)
        #expect(try String(contentsOf: deadline.target, encoding: .utf8) == deadline.store.text)
    }

    @Test func staleTimersAndWatcherCannotMutateNewBinding() async throws {
        let fixture = try await SaveTestFixture.make(.ordinary, idle: 0.15, deadline: 0.15)
        defer { fixture.remove() }
        let callback = try #require(fixture.watcher.onEvent)
        fixture.store.text = "Draft"
        #expect(fixture.store.save())
        let next = fixture.directory.appendingPathComponent("next.md")
        try Data("Draft".utf8).write(to: next)
        fixture.store.open(next)
        callback()
        try await Task.sleep(for: .milliseconds(250))
        #expect(fixture.store.fileURL == next && !fixture.store.isDirty && !fixture.store.hasExternalConflict)
        #expect(try String(contentsOf: next, encoding: .utf8) == "Draft")
    }
}
