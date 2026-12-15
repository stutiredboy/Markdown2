import CryptoKit
import Darwin
import Foundation

enum DocumentCopyOpenError: Error {
    case changed, unavailable, invalidData
}

/// A read-only pin keeps the committed inode alive, so even inode reuse cannot
/// turn a receipt into authority to open another file. All reads use pread;
/// sharing a receipt never shares a mutable file offset or a writable handle.
final class DocumentCopyFileReference: @unchecked Sendable, Equatable {
    let identity: DocumentCopyFileIdentity
    private let initialBirthTime: timespec
    private let descriptor: Int32

    private init(descriptor: Int32, information: stat) {
        self.descriptor = descriptor
        identity = DocumentCopyFileIdentity(information)
        initialBirthTime = information.st_birthtimespec
    }

    deinit { Darwin.close(descriptor) }

    func duplicateHandle() throws -> FileHandle {
        while true {
            let copy = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
            if copy >= 0 { return FileHandle(fileDescriptor: copy, closeOnDealloc: true) }
            let code = errno
            if code != EINTR { throw DocumentFileAccessError.system(code) }
        }
    }

    // Atomic replacement can preserve the previous file's creation time.
    var birthTime: (second: Int, nanosecond: Int) {
        var info = stat()
        let value = fstat(descriptor, &info) == 0 ? info.st_birthtimespec : initialBirthTime
        return (value.tv_sec, value.tv_nsec)
    }

    static func == (lhs: DocumentCopyFileReference, rhs: DocumentCopyFileReference) -> Bool {
        lhs.identity == rhs.identity
    }

    static func open(at url: URL, matching expected: DocumentCopyFileIdentity? = nil,
                     noFollowAncestors: Bool = false) throws -> DocumentCopyFileReference {
        let noFollow = noFollowAncestors ? O_NOFOLLOW_ANY : O_NOFOLLOW
        return try adopting(matching: expected) {
            Darwin.open(url.path, O_RDONLY | noFollow | O_NONBLOCK | O_CLOEXEC)
        }
    }

    static func open(at directory: Int32, name: String, matching expected: DocumentCopyFileIdentity) throws -> DocumentCopyFileReference {
        try adopting(matching: expected) {
            openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
    }

    private static func adopting(matching expected: DocumentCopyFileIdentity?,
                                 openDescriptor: () -> Int32) throws -> DocumentCopyFileReference {
        var descriptor = openDescriptor()
        while descriptor < 0, errno == EINTR { descriptor = openDescriptor() }
        guard descriptor >= 0 else { throw DocumentFileAccessError.system(errno) }
        do {
            let info = try DocumentStableRead.fileInfo(descriptor)
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  expected == nil || DocumentCopyFileIdentity(info) == expected else {
                throw DocumentFileAccessError.identityChanged
            }
            return DocumentCopyFileReference(descriptor: descriptor, information: info)
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    /// Refuse redirection, aliases and disappeared files. This is a gate, not a
    /// claim of filesystem CAS against arbitrary concurrent renames.
    func validate(at url: URL) throws {
        let entry = try DocumentStableRead.pathInfo(url, followingSymlink: false)
        let opened = try DocumentStableRead.fileInfo(descriptor)
        guard opened.st_nlink != 0 else { throw DocumentFileAccessError.missing }
        guard entry.st_mode & S_IFMT == S_IFREG, opened.st_mode & S_IFMT == S_IFREG,
              entry.st_nlink == 1, opened.st_nlink == 1,
              DocumentCopyFileIdentity(entry) == identity, DocumentCopyFileIdentity(opened) == identity else {
            throw DocumentFileAccessError.identityChanged
        }
    }

    /// Move handling uses the pinned object; it never falls back to a reused
    /// pathname when the object has been unlinked or acquired another link.
    func currentURL() -> URL? {
        try? verifiedCurrentURL()
    }

    func verifiedCurrentURL() throws -> URL {
        let info = try DocumentStableRead.fileInfo(descriptor)
        guard info.st_nlink != 0 else { throw DocumentFileAccessError.missing }
        guard info.st_nlink == 1 else { throw DocumentFileAccessError.identityChanged }
        let url = URL(fileURLWithPath: try verifiedCurrentPath())
        guard !url.pathComponents.contains(".Trash"), !url.pathComponents.contains(".Trashes") else {
            throw DocumentFileAccessError.missing
        }
        try validate(at: url)
        return url
    }

    /// The exact kernel spelling of the pinned entry, before URL normalization.
    func currentPath() -> String? {
        try? verifiedCurrentPath()
    }

    private func verifiedCurrentPath() throws -> String {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        while fcntl(descriptor, F_GETPATH, &path) != 0 {
            let code = errno
            if code != EINTR { throw DocumentFileAccessError.system(code) }
        }
        guard let result = String(validating: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) else {
            throw DocumentFileAccessError.io(EILSEQ)
        }
        return result
    }

    func read(at url: URL, expectedCount: Int? = nil, maximumCount: Int = Int.max) throws -> Data {
        try stableRead(at: url, retainingBytes: true, expectedCount: expectedCount, maximumCount: maximumCount).bytes
    }

    func stableRead(at url: URL, retainingBytes: Bool, expectedCount: Int? = nil,
                    maximumCount: Int = Int.max, checkCancellation: Bool = true) throws -> DocumentStableRead {
        try validate(at: url)
        let result = try DocumentStableRead.read(descriptor, retainingBytes: retainingBytes,
                                                expectedCount: expectedCount, maximumCount: maximumCount,
                                                checkCancellation: checkCancellation)
        try validate(at: url)
        guard result.stamp == DocumentFileStamp(try DocumentStableRead.fileInfo(descriptor)) else {
            throw DocumentFileAccessError.contentChanged
        }
        return result
    }

    /// Folder opens validate their directory-relative path independently. Read
    /// this descriptor directly so resolution cannot race with another open.
    func readPinned(expectedCount: Int? = nil, maximumCount: Int = Int.max) throws -> Data {
        let result = try DocumentStableRead.read(descriptor, retainingBytes: true,
            expectedCount: expectedCount, maximumCount: maximumCount)
        guard result.stamp.links == 1 else { throw DocumentFileAccessError.identityChanged }
        return result.bytes
    }
}

struct DocumentCopyOpenData: Sendable {
    let receipt: DocumentCopyReceipt
    let data: Data
}

struct DocumentCopyReader: Sendable {
    /// Race seams run against real descriptors and files, not mocked identities.
    var afterInitialValidation: @Sendable () throws -> Void = {}
    var afterRead: @Sendable () throws -> Void = {}

    func read(_ receipt: DocumentCopyReceipt) throws -> DocumentCopyOpenData {
        try Self.validateDirectory(receipt)
        try receipt.fileReference.validate(at: receipt.destinationURL)
        try afterInitialValidation()
        let data = try receipt.fileReference.read(at: receipt.destinationURL, expectedCount: receipt.byteCount)
        guard Data(SHA256.hash(data: data)) == receipt.contentHash else { throw DocumentCopyOpenError.changed }
        try afterRead()
        try Self.validateDirectory(receipt)
        try receipt.fileReference.validate(at: receipt.destinationURL)
        return DocumentCopyOpenData(receipt: receipt, data: data)
    }

    static func validateDirectory(_ receipt: DocumentCopyReceipt) throws {
        var info = stat()
        guard stat(receipt.destinationURL.deletingLastPathComponent().path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR,
              DocumentCopyFileIdentity(info) == receipt.directoryIdentity else { throw DocumentCopyOpenError.changed }
    }
}

/// Narrow save seams exercise real staged files and the atomic replacement
/// boundary for both ordinary and independently opened documents.
@MainActor
struct DocumentCopySaveIO {
    var writeTemporary: (Data, URL) throws -> Void = { try $0.write(to: $1) }
    var replace: (URL, URL) throws -> Void = {
        _ = try FileManager.default.replaceItemAt($0, withItemAt: $1, backupItemName: nil, options: [])
    }
}
