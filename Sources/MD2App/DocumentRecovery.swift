import Foundation
import Darwin

/// A bookmark follows identity across Finder renames/moves. Resolve it even
/// when the old path exists: someone may have created another file there.
struct DocumentFileIdentity: Codable, Sendable {
    var bookmark: Data?
    // Foundation may resolve a bookmark by path when that name has been reused.
    // Keep a live inode reference too. Do not serialize descriptors across runs.
    private var copyReference: DocumentCopyFileReference? = nil
    private var handle: FileHandle? = nil
    private var folderEntry: FolderEntry? = nil
    private enum CodingKeys: String, CodingKey { case bookmark, folderEntry }

    /// A recovered folder document must reattach to its verified file before
    /// it can save. Device, inode and birth time detect replacements at the
    /// same path even when their contents are identical.
    private struct FolderEntry: Codable, Equatable, Sendable {
        var device: dev_t
        var inode: ino_t
        var birthSecond: Int
        var birthNanosecond: Int

        init(_ reference: DocumentCopyFileReference) {
            device = reference.identity.device
            inode = reference.identity.inode
            let birthTime = reference.birthTime
            birthSecond = birthTime.second
            birthNanosecond = birthTime.nanosecond
        }
    }

    var isFolderFile: Bool { folderEntry != nil }

    init(url: URL, liveHandle: FileHandle? = nil) {
        bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        if let liveHandle {
            handle = liveHandle
        } else {
            let descriptor = open(url.path, O_EVTONLY | O_CLOEXEC)
            if descriptor >= 0 { handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true) }
        }
    }

    init(copyReference: DocumentCopyFileReference) {
        self.copyReference = copyReference
    }

    init(folderReference: DocumentCopyFileReference) {
        copyReference = folderReference
        folderEntry = FolderEntry(folderReference)
    }

    func matchesFolderEntry(_ reference: DocumentCopyFileReference) -> Bool {
        folderEntry == FolderEntry(reference)
    }

    func reopenFolderFile(at url: URL) -> DocumentCopyFileReference? {
        try? verifiedFolderFile(at: url)
    }

    func verifiedFolderFile(at url: URL) throws -> DocumentCopyFileReference {
        guard isFolderFile else { throw DocumentFileAccessError.identityChanged }
        let reference = try DocumentCopyFileReference.open(at: url, noFollowAncestors: true)
        guard matchesFolderEntry(reference) else { throw DocumentFileAccessError.identityChanged }
        return reference
    }

    func resolve(fallback: URL) -> URL? {
        try? resolveVerified(fallback: fallback)
    }

    func resolveVerified(fallback: URL) throws -> URL {
        if let copyReference {
            let resolved = try copyReference.verifiedCurrentURL()
            if isFolderFile {
                _ = try verifiedFolderFile(at: resolved)
                return resolved
            }
            return resolved.resolvingSymlinksInPath() == fallback.resolvingSymlinksInPath() ? fallback : resolved
        }
        if isFolderFile {
            _ = try verifiedFolderFile(at: fallback)
            return fallback
        }
        if let liveURL = try liveURL() { return try usableURL(liveURL, fallback: fallback) }
        if let bookmark {
            var stale = false
            if let resolved = try? URL(resolvingBookmarkData: bookmark,
                                      options: [.withoutUI, .withoutMounting],
                                      relativeTo: nil, bookmarkDataIsStale: &stale) {
                do {
                    _ = try DocumentStableRead.pathInfo(resolved, followingSymlink: true)
                    return try usableURL(resolved, fallback: fallback)
                } catch DocumentFileAccessError.missing {
                    if resolved.pathComponents.contains(".Trash") || resolved.pathComponents.contains(".Trashes") {
                        throw DocumentFileAccessError.missing
                    }
                }
            }
        }
        // Atomic replacement intentionally changes the inode at the same path.
        _ = try DocumentStableRead.pathInfo(fallback, followingSymlink: false)
        return try usableURL(fallback, fallback: fallback)
    }

    private func usableURL(_ resolved: URL, fallback: URL) throws -> URL {
        // Moving to Trash is deletion, not a new save destination.
        guard !resolved.pathComponents.contains(".Trash"),
              !resolved.pathComponents.contains(".Trashes") else { throw DocumentFileAccessError.missing }
        return resolved.resolvingSymlinksInPath() == fallback.resolvingSymlinksInPath() ? fallback : resolved
    }

    private func liveURL() throws -> URL? {
        guard let handle else { return nil }
        let info = try DocumentStableRead.fileInfo(handle.fileDescriptor)
        guard info.st_nlink > 0 else { return nil }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        while fcntl(handle.fileDescriptor, F_GETPATH, &path) != 0 {
            let code = errno
            if code != EINTR { throw DocumentFileAccessError.system(code) }
        }
        let bytes = path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let url = URL(fileURLWithPath: String(decoding: bytes, as: UTF8.self))
        let current: stat
        do {
            current = try DocumentStableRead.pathInfo(url, followingSymlink: true)
        } catch DocumentFileAccessError.missing { return nil }
        guard DocumentCopyFileIdentity(current) == DocumentCopyFileIdentity(info) else { return nil }
        return url
    }
}

struct DocumentRecoverySnapshot: Codable, Sendable {
    var version = 1
    var id: UUID
    var text: String
    var fileURL: URL?
    var identity: DocumentFileIdentity?
    var format: MarkdownFileFormat
    var fingerprint: DocumentFileFingerprint?
    var isDirty: Bool
    var windowFrame: String?
    var updatedAt = Date()
    var linkedSave: DocumentLinkedSaveIntent?
    var requiresConflictReview: Bool?

    private enum CodingKeys: String, CodingKey {
        case version, id, text, fileURL, identity, format, fingerprint, isDirty, windowFrame, updatedAt, linkedSave
        case requiresConflictReview
    }

    init(id: UUID, text: String, fileURL: URL?, identity: DocumentFileIdentity?,
         format: MarkdownFileFormat, fingerprint: DocumentFileFingerprint?, isDirty: Bool,
         windowFrame: String?) {
        self.id = id
        self.text = text
        self.fileURL = fileURL
        self.identity = identity
        self.format = format
        self.fingerprint = fingerprint
        self.isDirty = isDirty
        self.windowFrame = windowFrame
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        id = try values.decode(UUID.self, forKey: .id)
        text = try values.decodeIfPresent(String.self, forKey: .text) ?? ""
        fileURL = try values.decodeIfPresent(URL.self, forKey: .fileURL)
        identity = try values.decodeIfPresent(DocumentFileIdentity.self, forKey: .identity)
        format = try values.decode(MarkdownFileFormat.self, forKey: .format)
        fingerprint = try values.decodeIfPresent(DocumentFileFingerprint.self, forKey: .fingerprint)
        isDirty = try values.decode(Bool.self, forKey: .isDirty)
        windowFrame = try values.decodeIfPresent(String.self, forKey: .windowFrame)
        updatedAt = try values.decode(Date.self, forKey: .updatedAt)
        linkedSave = try values.decodeIfPresent(DocumentLinkedSaveIntent.self, forKey: .linkedSave)
        requiresConflictReview = try values.decodeIfPresent(Bool.self, forKey: .requiresConflictReview)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        try values.encode(id, forKey: .id)
        if isDirty || fileURL == nil { try values.encode(text, forKey: .text) }
        try values.encodeIfPresent(fileURL, forKey: .fileURL)
        try values.encodeIfPresent(identity, forKey: .identity)
        try values.encode(format, forKey: .format)
        try values.encodeIfPresent(fingerprint, forKey: .fingerprint)
        try values.encode(isDirty, forKey: .isDirty)
        try values.encodeIfPresent(windowFrame, forKey: .windowFrame)
        try values.encode(updatedAt, forKey: .updatedAt)
        try values.encodeIfPresent(linkedSave, forKey: .linkedSave)
        try values.encodeIfPresent(requiresConflictReview, forKey: .requiresConflictReview)
    }
}

/// One atomic record per open window. A bad record is retained for manual
/// recovery and does not prevent the other windows from being restored.
@MainActor
final class DocumentRecoveryRepository {
    let directory: URL
    private(set) var unreadableRecords: [URL] = []
    private var restorationMarker: URL { directory.appendingPathComponent("restore-in-progress") }
    var restorationWasInterrupted: Bool { FileManager.default.fileExists(atPath: restorationMarker.path) }

    func beginRestoration() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        try Data().write(to: restorationMarker, options: .atomic)
    }

    func finishRestoration() throws {
        if restorationWasInterrupted { try FileManager.default.removeItem(at: restorationMarker) }
    }

    init(directory: URL) { self.directory = directory }

    static func applicationRepository() -> DocumentRecoveryRepository {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // Test app bundles get their own namespace, never the developer's data.
        let identifier = Bundle.main.bundleIdentifier ?? "com.markdown2.app"
        return DocumentRecoveryRepository(directory: base.appendingPathComponent(identifier)
            .appendingPathComponent("Document Recovery", isDirectory: true))
    }

    func write(_ snapshot: DocumentRecoverySnapshot) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(snapshot)
        try data.write(to: recordURL(snapshot.id), options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: recordURL(snapshot.id).path)
    }

    func remove(_ id: UUID) throws {
        let url = recordURL(id)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    func load() throws -> [DocumentRecoverySnapshot] {
        unreadableRecords = []
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var records: [DocumentRecoverySnapshot] = []
        for url in urls where url.pathExtension == "json" {
            do {
                let snapshot = try JSONDecoder().decode(DocumentRecoverySnapshot.self, from: Data(contentsOf: url))
                guard snapshot.version == 1, url.lastPathComponent == "\(snapshot.id.uuidString).json" else {
                    unreadableRecords.append(url)
                    continue
                }
                // Migrate clean records written by older builds: remove their
                // redundant plaintext copy as soon as the repository is read.
                if !snapshot.isDirty, snapshot.fileURL != nil, !snapshot.text.isEmpty {
                    try? write(snapshot)
                }
                records.append(snapshot)
            } catch { unreadableRecords.append(url) }
        }
        return records.sorted { $0.updatedAt < $1.updatedAt }
    }

    private func recordURL(_ id: UUID) -> URL { directory.appendingPathComponent("\(id.uuidString).json") }
}
