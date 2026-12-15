import Darwin
import Foundation

/// The directory entry and target verified before a save starts. A descriptor
/// pins an occupied target until publication or abandonment.
enum DocumentSaveDestination {
    case existing(Existing)
    case vacant(Directory)

    struct Directory {
        let url: URL
        let identity: DocumentCopyFileIdentity

        init(containing file: URL) throws {
            url = file.deletingLastPathComponent()
            let info = try DocumentStableRead.pathInfo(url, followingSymlink: true)
            guard info.st_mode & S_IFMT == S_IFDIR else { throw DocumentFileAccessError.identityChanged }
            identity = DocumentCopyFileIdentity(info)
        }

        func validate() throws {
            let info = try DocumentStableRead.pathInfo(url, followingSymlink: true)
            guard info.st_mode & S_IFMT == S_IFDIR, DocumentCopyFileIdentity(info) == identity else {
                throw DocumentFileAccessError.identityChanged
            }
        }
    }

    struct Entry: Equatable {
        let type: mode_t
        let identity: DocumentCopyFileIdentity

        init(_ info: stat) {
            type = info.st_mode & S_IFMT
            identity = DocumentCopyFileIdentity(info)
        }
    }

    final class Existing {
        let url: URL
        let parent: Directory
        let entry: Entry
        let identity: DocumentCopyFileIdentity
        let linkCount: nlink_t
        let noFollowAncestors: Bool
        private let handle: FileHandle

        var pinnedIdentity: DocumentFileIdentity { DocumentFileIdentity(url: url, liveHandle: handle) }

        init(at url: URL, noFollowAncestors: Bool) throws {
            self.url = url
            self.noFollowAncestors = noFollowAncestors
            parent = try Directory(containing: url)
            entry = Entry(try DocumentStableRead.pathInfo(url, followingSymlink: false))
            guard entry.type == S_IFREG || (!noFollowAncestors && entry.type == S_IFLNK) else {
                throw DocumentFileAccessError.identityChanged
            }
            handle = try Self.open(url, entry: entry, noFollowAncestors: noFollowAncestors)
            let opened = try DocumentStableRead.fileInfo(handle.fileDescriptor)
            guard opened.st_mode & S_IFMT == S_IFREG, opened.st_nlink > 0 else {
                throw DocumentFileAccessError.identityChanged
            }
            identity = DocumentCopyFileIdentity(opened)
            linkCount = opened.st_nlink
            try validate()
        }

        private static func open(_ url: URL, entry: Entry, noFollowAncestors: Bool) throws -> FileHandle {
            let flags = noFollowAncestors ? O_NOFOLLOW_ANY : (entry.type == S_IFREG ? O_NOFOLLOW : 0)
            while true {
                let descriptor = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | flags)
                if descriptor >= 0 { return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true) }
                let code = errno
                if code == EINTR { continue }
                if code == ENOENT, entry.type == S_IFLNK { throw DocumentFileAccessError.identityChanged }
                throw DocumentFileAccessError.system(code)
            }
        }

        func openForLock() throws -> FileHandle {
            let lock = try Self.open(url, entry: entry, noFollowAncestors: noFollowAncestors)
            try validate(descriptor: lock.fileDescriptor)
            return lock
        }

        func validate(descriptor: Int32? = nil, matching stamp: DocumentFileStamp? = nil) throws {
            try parent.validate()
            if noFollowAncestors {
                let physical = try Self.open(url, entry: entry, noFollowAncestors: true)
                let info = try DocumentStableRead.fileInfo(physical.fileDescriptor)
                guard DocumentCopyFileIdentity(info) == identity else { throw DocumentFileAccessError.identityChanged }
            }
            let currentEntry = Entry(try DocumentStableRead.pathInfo(url, followingSymlink: false))
            guard currentEntry == entry else { throw DocumentFileAccessError.identityChanged }
            let target = try DocumentStableRead.pathInfo(url, followingSymlink: entry.type == S_IFLNK)
            let opened = try DocumentStableRead.fileInfo(descriptor ?? handle.fileDescriptor)
            guard target.st_mode & S_IFMT == S_IFREG, opened.st_mode & S_IFMT == S_IFREG,
                  DocumentCopyFileIdentity(target) == identity, DocumentCopyFileIdentity(opened) == identity,
                  target.st_nlink == linkCount, opened.st_nlink == linkCount else {
                throw DocumentFileAccessError.identityChanged
            }
            if let stamp, stamp != DocumentFileStamp(opened) {
                throw DocumentFileAccessError.contentChanged
            }
        }

        func read(descriptor: Int32? = nil, retainingBytes: Bool = false) throws -> DocumentStableRead {
            let descriptor = descriptor ?? handle.fileDescriptor
            try validate(descriptor: descriptor)
            let read = try DocumentStableRead.read(descriptor, retainingBytes: retainingBytes)
            try validate(descriptor: descriptor, matching: read.stamp)
            return read
        }
    }

    static func capture(at url: URL, requiresVacant: Bool, noFollowAncestors: Bool) throws -> Self {
        let parent = try Directory(containing: url)
        do {
            _ = try DocumentStableRead.pathInfo(url, followingSymlink: false)
        } catch DocumentFileAccessError.missing {
            try parent.validate()
            return .vacant(parent)
        }
        guard !requiresVacant else { throw DocumentFileAccessError.identityChanged }
        let existing = try Existing(at: url, noFollowAncestors: noFollowAncestors)
        guard parent.identity == existing.parent.identity else { throw DocumentFileAccessError.identityChanged }
        return .existing(existing)
    }
}
