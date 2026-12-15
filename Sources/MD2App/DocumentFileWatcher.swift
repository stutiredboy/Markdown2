import CryptoKit
import Darwin
import Foundation

enum DocumentFileAccessError: Error, Equatable {
    case missing
    case identityChanged
    case contentChanged
    case busy
    case io(Int32)
    case publishedUnverified

    static func system(_ code: Int32) -> Self {
        switch code {
        case ENOENT: .missing
        case ELOOP, ENOTDIR: .identityChanged
        case EWOULDBLOCK: .busy
        default: .io(code)
        }
    }
}

struct DocumentFileStamp: Equatable {
    let identity: DocumentCopyFileIdentity
    let links: nlink_t
    let size: off_t
    let modification: timespec
    let change: timespec

    init(_ info: stat) {
        identity = DocumentCopyFileIdentity(info)
        links = info.st_nlink
        size = info.st_size
        modification = info.st_mtimespec
        change = info.st_ctimespec
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity && lhs.links == rhs.links && lhs.size == rhs.size
            && lhs.modification.tv_sec == rhs.modification.tv_sec
            && lhs.modification.tv_nsec == rhs.modification.tv_nsec
            && lhs.change.tv_sec == rhs.change.tv_sec
            && lhs.change.tv_nsec == rhs.change.tv_nsec
    }
}

struct DocumentStableRead {
    let stamp: DocumentFileStamp
    let hash: Data
    let bytes: Data

    var fingerprint: DocumentFileFingerprint {
        let modified = stamp.modification
        return DocumentFileFingerprint(
            modificationDate: Date(timeIntervalSince1970: Double(modified.tv_sec) + Double(modified.tv_nsec) / 1e9),
            contentHash: hash)
    }

    static func read(_ descriptor: Int32, retainingBytes: Bool, expectedCount: Int? = nil,
                     maximumCount: Int = Int.max, checkCancellation: Bool = true) throws -> Self {
        if checkCancellation { try Task.checkCancellation() }
        let info = try fileInfo(descriptor)
        guard info.st_mode & S_IFMT == S_IFREG else { throw DocumentFileAccessError.identityChanged }
        let before = DocumentFileStamp(info)
        guard before.size >= 0, before.size <= maximumCount else { throw DocumentFileAccessError.io(EFBIG) }
        guard expectedCount == nil || expectedCount == Int(before.size) else {
            throw DocumentFileAccessError.contentChanged
        }
        var buffer = Data(count: min(Int(before.size), 64 * 1024))
        var bytes = Data()
        if retainingBytes { bytes.reserveCapacity(Int(before.size)) }
        var digest = SHA256()
        var offset: off_t = 0
        while offset < before.size {
            if checkCancellation { try Task.checkCancellation() }
            let requested = min(Int(before.size - offset), buffer.count)
            let amount = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, requested, offset) }
            if amount < 0 {
                let code = errno
                if code == EINTR { continue }
                throw DocumentFileAccessError.system(code)
            }
            guard amount > 0 else { throw DocumentFileAccessError.contentChanged }
            buffer.withUnsafeBytes { storage in
                let chunk = UnsafeRawBufferPointer(rebasing: storage[..<amount])
                digest.update(bufferPointer: chunk)
                if retainingBytes { bytes.append(chunk.bindMemory(to: UInt8.self)) }
            }
            offset += off_t(amount)
        }
        if checkCancellation { try Task.checkCancellation() }
        let after = DocumentFileStamp(try fileInfo(descriptor))
        guard before.identity == after.identity, before.links == after.links else {
            throw DocumentFileAccessError.identityChanged
        }
        guard before == after else { throw DocumentFileAccessError.contentChanged }
        return Self(stamp: after, hash: Data(digest.finalize()), bytes: bytes)
    }

    static func fileInfo(_ descriptor: Int32) throws -> stat {
        var info = stat()
        while fstat(descriptor, &info) != 0 {
            let code = errno
            if code != EINTR { throw DocumentFileAccessError.system(code) }
        }
        return info
    }

    static func pathInfo(_ url: URL, followingSymlink: Bool) throws -> stat {
        var info = stat()
        while (followingSymlink ? stat(url.path, &info) : lstat(url.path, &info)) != 0 {
            let code = errno
            if code != EINTR { throw DocumentFileAccessError.system(code) }
        }
        return info
    }
}

/// The last content this app read from or wrote to a document's backing file:
/// its modification date plus a SHA-256 of the bytes. The hash — not the date —
/// decides whether an event is a real external change, so the app's own atomic
/// saves and metadata-only touches never masquerade as one.
struct DocumentFileFingerprint: Codable, Equatable, Sendable {
    var modificationDate: Date?
    var contentHash: Data

    static func hash(of data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    static func of(data: Data, at url: URL) -> DocumentFileFingerprint {
        DocumentFileFingerprint(
            modificationDate: modificationDate(at: url),
            contentHash: hash(of: data)
        )
    }

    /// The file's on-disk fingerprint right now, or `nil` when it is missing
    /// or unreadable (deleted, moved, mid-replacement).
    static func current(at url: URL, reference: DocumentCopyFileReference? = nil) -> DocumentFileFingerprint? {
        try? read(at: url, reference: reference).fingerprint
    }

    static func read(at url: URL, reference: DocumentCopyFileReference? = nil,
                     retainingBytes: Bool = false) throws -> DocumentStableRead {
        if let reference { return try reference.stableRead(at: url, retainingBytes: retainingBytes) }
        let file = try DocumentSaveDestination.Existing(at: url, noFollowAncestors: false)
        return try file.read(retainingBytes: retainingBytes)
    }

    static func modificationDate(at url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}

enum FingerprintComparison: Equatable, Sendable {
    /// Same bytes (the date may have changed — a touch, or our own save's
    /// rename event).
    case unchanged
    /// Different bytes: a genuine external modification or replacement.
    case contentChanged
    /// The file is gone (deleted or moved away).
    case missing
}

extension DocumentFileFingerprint {
    static func comparison(
        lastKnown: DocumentFileFingerprint,
        current: DocumentFileFingerprint?
    ) -> FingerprintComparison {
        guard let current else { return .missing }
        return current.contentHash == lastKnown.contentHash ? .unchanged : .contentChanged
    }
}

/// What the store does about an observed change to the backing file.
enum ExternalChangeAction: Equatable, Sendable {
    case ignore
    case reloadPreservingViewport
    case presentConflict
    case markDeletedDirty
}

enum ExternalChangeDecision {
    /// Pure mapping from (what happened on disk, unsaved edits?) to the store
    /// action: a clean document follows the disk, a dirty one is asked, and a
    /// vanished file leaves memory as the only truthful copy — marked dirty so
    /// close/quit protection applies.
    static func action(for comparison: FingerprintComparison, isDirty: Bool) -> ExternalChangeAction {
        switch comparison {
        case .unchanged:
            return .ignore
        case .contentChanged:
            return isDirty ? .presentConflict : .reloadPreservingViewport
        case .missing:
            return .markDeletedDirty
        }
    }
}

/// Watches one file path and signals "something happened here — evaluate".
/// Distinguishing modified/replaced/deleted is the fingerprint's job, not the
/// watcher's. Injectable so store behavior is testable without file-system
/// event timing.
@MainActor
protocol DocumentFileWatching: AnyObject {
    var onEvent: (() -> Void)? { get set }
    func watch(url: URL)
    func stop()
}

/// Dispatch-source file watcher on an `O_EVTONLY` descriptor.
///
/// Atomic-save editors replace the file (write temp + rename over), which
/// delivers `.rename`/`.delete` on the *old* inode and leaves the descriptor
/// stale — so on those flags the watcher re-arms on the path, retrying briefly
/// while the swap settles, then polling slowly while the file stays missing so
/// an external restore (e.g. `git checkout`) is picked up again. Events are
/// debounced, and a momentarily-absent path is given a beat to settle before
/// the event fires, so a replacement is evaluated as a modification rather
/// than a deletion.
@MainActor
final class DispatchSourceFileWatcher: DocumentFileWatching {
    var onEvent: (() -> Void)?

    private var url: URL?
    private var source: DispatchSourceFileSystemObject?
    private var debounceWork: DispatchWorkItem?
    private var rearmWork: DispatchWorkItem?

    private static let debounceInterval: TimeInterval = 0.2
    private static let settleRetryInterval: TimeInterval = 0.1
    private static let settleMaxRetries = 5
    /// Quick retries cover an in-flight atomic replacement…
    private static let rearmQuickRetries = 8
    /// …after which a missing file is polled slowly until it comes back.
    private static let missingPollInterval: TimeInterval = 2.0

    func watch(url: URL) {
        self.url = url
        cancelRearm()
        if !arm() {
            scheduleRearm(attempt: 0)
        }
    }

    func stop() {
        url = nil
        debounceWork?.cancel()
        debounceWork = nil
        cancelRearm()
        source?.cancel()
        source = nil
    }

    deinit {
        // The cancel handler closes the descriptor; cancel is thread-safe.
        source?.cancel()
    }

    @discardableResult
    private func arm() -> Bool {
        source?.cancel()
        source = nil
        guard let url else { return false }
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return false }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .extend, .attrib, .rename, .delete],
            queue: .main
        )
        source.setEventHandler { [weak self, weak source] in
            // Source data resets when the handler returns; read it here.
            let flags = source?.data ?? []
            Task { @MainActor in self?.handleSourceEvent(flags) }
        }
        source.setCancelHandler {
            close(descriptor)
        }
        source.resume()
        self.source = source
        return true
    }

    private func handleSourceEvent(_ flags: DispatchSource.FileSystemEvent) {
        guard url != nil else { return }
        if flags.contains(.rename) || flags.contains(.delete) {
            // The descriptor tracks the old inode now; watch the path again.
            scheduleRearm(attempt: 0)
        }
        scheduleDebouncedEvent()
    }

    private func scheduleRearm(attempt: Int) {
        cancelRearm()
        guard url != nil else { return }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.attemptRearm(attempt: attempt) }
        }
        rearmWork = work
        let delay = attempt < Self.rearmQuickRetries ? Self.settleRetryInterval : Self.missingPollInterval
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func attemptRearm(attempt: Int) {
        guard url != nil else { return }
        if arm() {
            // Watching a fresh inode: the file was replaced or restored, so
            // let the owner evaluate what is there now.
            scheduleDebouncedEvent()
        } else {
            scheduleRearm(attempt: attempt + 1)
        }
    }

    private func cancelRearm() {
        rearmWork?.cancel()
        rearmWork = nil
    }

    private func scheduleDebouncedEvent() {
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.fireEventIfSettled(retriesLeft: Self.settleMaxRetries) }
        }
        debounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.debounceInterval, execute: work)
    }

    private func fireEventIfSettled(retriesLeft: Int) {
        guard let url else { return }
        // Mid-replacement the path is briefly absent; give it a beat so a swap
        // is evaluated as a modification, not a deletion.
        if !FileManager.default.fileExists(atPath: url.path), retriesLeft > 0 {
            let work = DispatchWorkItem { [weak self] in
                Task { @MainActor in self?.fireEventIfSettled(retriesLeft: retriesLeft - 1) }
            }
            debounceWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleRetryInterval, execute: work)
            return
        }
        onEvent?()
    }
}
