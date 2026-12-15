import Darwin
import Foundation

/// Persisted only while an update of a shared inode might be incomplete.
struct DocumentLinkedSaveIntent: Codable, Sendable {
    let fileKey: String?
    let targetHash: Data
}

/// Pins the shared inode for verification and writing. Other Markdown2
/// instances cooperate through flock. The descriptor and read validation also
/// catch path replacement and changes made before a noncooperating writer.
final class DocumentLinkedSaveFile {
    struct Contents {
        let data: Data
        let hash: Data
        fileprivate let version: DocumentFileStamp
    }

    let handle: FileHandle
    let historyID: DocumentHistoryFileID?
    private let target: DocumentSaveDestination.Existing
    var pinnedIdentity: DocumentFileIdentity { target.pinnedIdentity }

    convenience init(at url: URL, writable: Bool) throws {
        try self.init(target: DocumentSaveDestination.Existing(at: url, noFollowAncestors: false), writable: writable)
    }

    init(target: DocumentSaveDestination.Existing, writable: Bool) throws {
        self.target = target
        // Foundation may present /private/var as /var even after resolving
        // symlinks. Open the kernel path so O_NOFOLLOW_ANY can guard it.
        guard let path = realpath(target.url.path, nil) else {
            throw DocumentFileAccessError.system(errno)
        }
        defer { free(path) }
        let mode = writable ? O_RDWR : O_RDONLY
        let descriptor = Darwin.open(path, mode | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw DocumentFileAccessError.system(errno) }
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let lock = writable ? LOCK_EX : LOCK_SH
        while flock(descriptor, lock | LOCK_NB) != 0 {
            let code = errno
            if code != EINTR { throw DocumentFileAccessError.system(code) }
        }
        let info = try DocumentStableRead.fileInfo(descriptor)
        let canonicalURL = URL(fileURLWithPath: String(cString: path))
        historyID = DocumentHistoryFileID(url: canonicalURL).flatMap { $0.matches(info) ? $0 : nil }
        _ = try validate()
    }

    deinit { flock(handle.fileDescriptor, LOCK_UN) }

    @discardableResult
    func validate(matching contents: Contents? = nil, requiresHardLinks: Bool = false) throws -> stat {
        try target.validate(descriptor: handle.fileDescriptor, matching: contents?.version)
        let opened = try DocumentStableRead.fileInfo(handle.fileDescriptor)
        if requiresHardLinks, opened.st_nlink <= 1 {
            throw DocumentFileAccessError.identityChanged
        }
        return opened
    }

    func read(checkCancellation: Bool = true) throws -> Contents {
        try validate()
        let read = try DocumentStableRead.read(handle.fileDescriptor, retainingBytes: true,
                                               checkCancellation: checkCancellation)
        let contents = Contents(data: read.bytes, hash: read.hash, version: read.stamp)
        try validate(matching: contents)
        return contents
    }

    /// The offset is nil for a new save or rollback. A confirmed recovery
    /// appends to a verified prefix, so another interruption can be retried.
    static func write(_ data: Data, to handle: FileHandle, resumingAt offset: Int?) throws {
        if let offset {
            // An uncooperative process can still write through another
            // descriptor. O_APPEND avoids overwriting bytes it just added.
            let flags = fcntl(handle.fileDescriptor, F_GETFL)
            guard flags >= 0, fcntl(handle.fileDescriptor, F_SETFL, flags | O_APPEND) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard try handle.seekToEnd() == UInt64(offset) else { throw DocumentCopyOpenError.changed }
        } else {
            try handle.truncate(atOffset: 0)
            try handle.seek(toOffset: 0)
        }
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }
}
