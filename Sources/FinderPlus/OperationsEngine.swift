import Foundation
import CryptoKit
import Darwin

enum OperationFailure: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

/// Pins the directory used by a rename; an absolute path check alone cannot do that.
private struct OperationParent {
    let descriptor: Int32
    let identity: String

    init(of item: URL, expected: String? = nil) throws {
        let name = item.lastPathComponent
        guard item.isFileURL, item.path.hasPrefix("/"), !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            throw OperationFailure.message("A file operation requires a named item below a directory: \(item.path)")
        }
        let parent = item.deletingLastPathComponent().resolvingSymlinksInPath()
        let fd = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(fd)
            throw error
        }
        let identity = "\(parent.path):\(UInt32(bitPattern: info.st_dev)):\(info.st_ino)"
        guard expected == nil || expected == identity else {
            close(fd)
            throw OperationFailure.message("A parent directory moved or changed. Restore its original location before retrying: \(item.path)")
        }
        self.descriptor = fd
        self.identity = identity
    }

    func validate(_ item: URL) throws {
        let current = try OperationParent(of: item, expected: identity)
        close(current.descriptor)
    }

    func leaf(_ item: URL) throws -> stat {
        var info = stat()
        guard fstatat(descriptor, item.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return info
    }

    func validate(_ item: URL, unchanged before: stat) throws {
        let now = try leaf(item)
        // macOS can update Trash security attributes asynchronously; ctime is not a content-change signal.
        guard before.st_dev == now.st_dev, before.st_ino == now.st_ino, before.st_mode == now.st_mode,
              before.st_size == now.st_size,
              before.st_mtimespec.tv_sec == now.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == now.st_mtimespec.tv_nsec else {
            throw OperationFailure.message("File changed during validation; no move was attempted: \(item.path)")
        }
    }

    func rename(_ source: URL, to destination: URL, parent: OperationParent) throws {
        // No atomic source-inode comparison exists here; apply() detects swaps afterward and retains recovery.
        // No path-based or cross-volume fallback: EXCL must hold at the actual rename boundary.
        guard renameatx_np(descriptor, source.lastPathComponent, parent.descriptor, destination.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

/// Every folder above `path`: "/a/b/c" → ["/", "/a", "/a/b"], "a/b" → ["a"]. Checking these against a
/// Set finds nested items in O(n·depth) instead of comparing every pair.
func ancestorPaths(_ path: String) -> [String] {
    path.indices.compactMap { index in
        guard path[index] == "/" else { return nil }
        let ancestor = index == path.startIndex ? "/" : String(path[..<index])
        return ancestor == path ? nil : ancestor
    }
}

func isUndoStorageName(_ name: String) -> Bool {
    name.hasPrefix(".FinderPlus-") && name.utf8.count == 48 && UUID(uuidString: String(name.dropFirst(12))) != nil
}

/// Inclusive containment for normalized paths, including the filesystem root.
func pathIsWithin(_ path: String, _ root: String) -> Bool {
    path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
}

enum ConflictChoice: Sendable { case keepBoth, skip, replace, merge, cancel }
struct OperationConflict: Sendable {
    let source: URL
    let destination: URL
    let canMerge: Bool
    let preview: String
}
struct OperationsRecovery: Identifiable, Sendable {
    let id: UUID
    let title: String
    let detail: String
}

actor OperationControl {
    private var paused = false
    private var cancelled = false
    private(set) var copiedBytes: Int64 = 0
    func addCopied(_ count: Int) { copiedBytes += Int64(count) }
    func setPaused(_ value: Bool) { paused = value }
    func cancel() { cancelled = true; paused = false }
    func checkpoint() async throws {
        while paused && !cancelled { try await Task.sleep(nanoseconds: 100_000_000) }
        if cancelled || Task.isCancelled { throw CancellationError() }
    }
}

struct OperationMove: Codable, Equatable {
    var from: String
    var to: String
    var signature: String
    var applied: Bool = false
    var trashBookmark: Data? = nil
    var fromParent: String
    var toParent: String
    /// Metadata fingerprints detect observed edits; they cannot lock out concurrent writers.
    /// nil: an older journal entry fingerprinted with contents.
    var metadataOnly: Bool? = nil
}
struct OperationRecord: Codable, Equatable {
    var id: UUID
    var title: String
    var state: String = "working"
    var moves: [OperationMove] = []
    var pending: Int? = nil
    var pendingForward: Bool = true
    var artifacts: [String] = []
    var error: String? = nil
    /// Removed empty staging roots and their containing directory identities; Undo allocates fresh roots.
    var releasedStorage: [String: String]? = nil
    var isFinished: Bool {
        switch state {
        case "committed", "undone", "cancelled", "superseded": return true
        default: return false
        }
    }
}
struct OperationStorage: Codable, Equatable {
    var path: String
    let device: UInt64
    let inode: UInt64
    let owner: UInt32
    var parent: String
    var signature: String?
    var pendingTrash: Data?
    var trashedAt: String?
    var removing: Bool? = nil
}

struct OperationJournal: Codable, Equatable {
    var version = 1
    var records: [OperationRecord] = []
    var storage: [OperationStorage]?
    var clearingHistory: Bool?
}

/// One appended journal change: small fields whole, the growing lists only at indices that changed,
/// so a write costs the size of the change instead of the size of the whole history.
struct JournalPatch: Codable {
    struct Record: Codable {
        var index: Int
        var head: OperationRecord
        var moveCount: Int
        var moves: [Int: OperationMove]
        var artifactCount: Int
        var artifacts: [Int: String]
    }
    var recordCount: Int
    var records: [Record]
    var storageCount: Int?
    var storage: [Int: OperationStorage]
    var clearingHistory: Bool?

    init(from old: OperationJournal, to new: OperationJournal) {
        records = new.records.indices.compactMap { index in
            let before = old.records.indices.contains(index) ? old.records[index] : nil
            let record = new.records[index]
            guard before != record else { return nil }
            var head = record
            head.moves = []; head.artifacts = []
            return Record(index: index, head: head, moveCount: record.moves.count, moves: Self.changes(before?.moves ?? [], record.moves),
                          artifactCount: record.artifacts.count, artifacts: Self.changes(before?.artifacts ?? [], record.artifacts))
        }
        recordCount = new.records.count
        storageCount = new.storage?.count
        storage = Self.changes(old.storage ?? [], new.storage ?? [])
        clearingHistory = new.clearingHistory
    }

    func apply(to journal: inout OperationJournal) throws {
        journal.records.removeLast(max(0, journal.records.count - recordCount))
        for change in records {
            var record = change.head
            if journal.records.indices.contains(change.index) {
                record.moves = journal.records[change.index].moves
                record.artifacts = journal.records[change.index].artifacts
            }
            try Self.merge(&record.moves, count: change.moveCount, change.moves)
            try Self.merge(&record.artifacts, count: change.artifactCount, change.artifacts)
            try Self.merge(&journal.records, count: max(journal.records.count, change.index + 1), [change.index: record])
        }
        guard journal.records.count == recordCount else { throw OperationFailure.message("Operations journal log is inconsistent.") }
        if let storageCount {
            var list = journal.storage ?? []
            try Self.merge(&list, count: storageCount, storage)
            journal.storage = list
        } else { journal.storage = nil }
        journal.clearingHistory = clearingHistory
    }

    private static func changes<T: Equatable>(_ old: [T], _ new: [T]) -> [Int: T] {
        var result: [Int: T] = [:]
        for index in new.indices where !old.indices.contains(index) || old[index] != new[index] { result[index] = new[index] }
        return result
    }

    private static func merge<T>(_ list: inout [T], count: Int, _ changes: [Int: T]) throws {
        list.removeLast(max(0, list.count - count))
        for (index, value) in changes.sorted(by: { $0.key < $1.key }) {
            if index < list.count { list[index] = value }
            else if index == list.count { list.append(value) }
            else { throw OperationFailure.message("Operations journal log is out of order.") }
        }
        guard list.count == count else { throw OperationFailure.message("Operations journal log is inconsistent.") }
    }
}

struct OperationHistoryScope: Sendable {
    let revision: String
    let paths: [String]
    let recordCount: Int
}

struct OperationSnapshot: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let owner: UInt32
    let size: UInt64
    let modified: Double
    let type: String

    static func capture(_ url: URL) throws -> OperationSnapshot? {
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            return OperationSnapshot(device: (attrs[.systemNumber] as? UInt64) ?? 0,
                                     inode: (attrs[.systemFileNumber] as? UInt64) ?? 0,
                                     owner: (attrs[.ownerAccountID] as? UInt32) ?? UInt32.max,
                                     size: (attrs[.size] as? UInt64) ?? 0,
                                     modified: (attrs[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0,
                                     type: (attrs[.type] as? FileAttributeType)?.rawValue ?? "")
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return nil
        }
    }
}

struct OperationPlannedCopy: Sendable {
    let source: URL
    let destination: URL
    let sourceSnapshot: OperationSnapshot
    let destinationSnapshot: OperationSnapshot?
    let reviewed: FolderComparison.Copy?
    let allowCloudDownloads: Bool
    init(source: URL, destination: URL, reviewed: FolderComparison.Copy? = nil, allowCloudDownloads: Bool = false) throws {
        guard let snapshot = try OperationSnapshot.capture(source) else { throw OperationFailure.message("Sync source no longer exists: \(source.path)") }
        self.source = source; self.destination = destination
        sourceSnapshot = snapshot
        destinationSnapshot = try OperationSnapshot.capture(destination)
        self.reviewed = reviewed
        self.allowCloudDownloads = allowCloudDownloads
    }
    func validate() throws {
        guard try OperationSnapshot.capture(source) == sourceSnapshot,
              try OperationSnapshot.capture(destination) == destinationSnapshot else {
            throw OperationFailure.message("A synchronization item changed after review. Refresh the comparison before trying again: \(destination.path)")
        }
        if let reviewed { try reviewed.validate(allowCloudDownloads: allowCloudDownloads) }
    }
}

enum OperationRequest: Sendable {
    case transfer([URL], URL, Bool)
    case duplicate([URL])
    case rename([(URL, String)])
    case folder(URL, String, moving: [URL] = [])
    case trash([URL])
    case putBack([URL])
    case archive([URL], URL)
    case alias([URL], URL)
    case synchronize([OperationPlannedCopy])
    case undo, redo, recover(UUID), abandon(UUID), clearHistory(OperationHistoryScope)
    /// History and recovery actions are re-run from their own buttons instead.
    var isRetryable: Bool { switch self { case .undo, .redo, .recover, .abandon, .clearHistory: return false; default: return true } }
    var copySources: [URL] {
        switch self {
        case .transfer(let urls, _, _), .duplicate(let urls): return urls
        case .synchronize(let copies): return copies.map(\.source)
        default: return []
        }
    }
}

actor OperationsEngine {
    typealias Review = @Sendable (OperationConflict) async -> ConflictChoice
    typealias Progress = @Sendable (Double, String) async -> Void
    private let fm = FileManager.default
    private let journalURL: URL
    private var journal = OperationJournal()
    /// What the snapshot plus the log on disk hold; persist() appends the difference to `journal`.
    private var persisted = OperationJournal()
    private var snapshotDigest = ""
    private var logStarted = false
    private var ownedArtifactNames: Set<String> = []
    private var loadError: String?

    init(directory: URL) {
        journalURL = directory.appendingPathComponent("operations.json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            (journal, snapshotDigest, logStarted) = try Self.readJournal(journalURL)
            persisted = journal
            ownedArtifactNames = Set(journal.records.flatMap(\.artifacts).map { URL(fileURLWithPath: $0).lastPathComponent })
        } catch { loadError = "Operations journal unavailable: \(error.localizedDescription)" }
    }

    private var logURL: URL { Self.logURL(journalURL) }
    /// Cuts a final line a crash left without its newline, so the next append starts on a fresh line
    /// instead of extending the broken one into JSON that can never be read.
    static func trimTornTail(_ url: URL) {
        guard let data = try? Data(contentsOf: url), let last = data.last, last != 0x0A else { return }
        _ = truncate(url.path, off_t(data.lastIndex(of: 0x0A).map { $0 + 1 } ?? 0))
    }
    private static func logURL(_ journal: URL) -> URL { journal.deletingLastPathComponent().appendingPathComponent("operations.log") }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func load() throws {
        (journal, snapshotDigest, logStarted) = try Self.readJournal(journalURL)
        if logStarted { Self.trimTornTail(logURL) } // load() runs under the operations lock, so no writer is mid-append
        persisted = journal
        ownedArtifactNames = Set(journal.records.flatMap(\.artifacts).map { URL(fileURLWithPath: $0).lastPathComponent })
    }

    /// The snapshot with its log replayed, the snapshot's digest, and whether the log belongs to that snapshot.
    private static func readJournal(_ url: URL) throws -> (OperationJournal, String, Bool) {
        let snapshot = try OperationSnapshot.capture(url) == nil ? Data() : Data(contentsOf: url)
        let digest = digest(snapshot)
        var loaded = snapshot.isEmpty ? OperationJournal() : try JSONDecoder().decode(OperationJournal.self, from: snapshot)
        var logMatches = false
        if try OperationSnapshot.capture(logURL(url)) != nil {
            // A final line without its newline was cut short by a crash; the change it guarded never ran.
            let lines = try Data(contentsOf: logURL(url)).split(separator: 0x0A, omittingEmptySubsequences: false).dropLast().map { Data($0) }
            // A log begun against an older snapshot was already folded into this one by compaction.
            if let header = lines.first, (try? JSONDecoder().decode(String.self, from: header)) == digest {
                logMatches = true
                for line in lines.dropFirst() { try JSONDecoder().decode(JournalPatch.self, from: line).apply(to: &loaded) }
            }
        }
        guard loaded.version == 1 else { throw OperationFailure.message("Unsupported operations journal version. The existing journal was not changed.") }
        let states: Set<String> = ["working", "committed", "undone", "cancelled", "superseded", "undoing", "redoing", "interrupted"]
        guard Set(loaded.records.map(\.id)).count == loaded.records.count else { throw OperationFailure.message("Duplicate journal records.") }
        for record in loaded.records {
            guard states.contains(record.state), record.pending.map({ record.moves.indices.contains($0) }) ?? true else { throw OperationFailure.message("Invalid journal operation state.") }
            for step in record.moves {
                guard step.from.hasPrefix("/"), step.to.hasPrefix("/"), !step.fromParent.isEmpty, !step.toParent.isEmpty,
                      step.signature.count == 64, step.signature.allSatisfy({ $0.isHexDigit }) else { throw OperationFailure.message("Invalid journal file reference.") }
            }
            guard record.artifacts.allSatisfy({ path in
                let name = URL(fileURLWithPath: path).lastPathComponent
                return path.hasPrefix("/") && isUndoStorageName(name)
            }) else { throw OperationFailure.message("Invalid journal staging reference.") }
            guard (record.releasedStorage ?? [:]).allSatisfy({ path, parent in
                path.hasPrefix("/") && isUndoStorageName(URL(fileURLWithPath: path).lastPathComponent)
                    && !parent.isEmpty && !record.artifacts.contains(path)
            }) else { throw OperationFailure.message("Invalid released staging reference.") }
        }
        let registered = Set(loaded.records.flatMap(\.artifacts))
        let storage = loaded.storage ?? []
        guard Set(storage.map(\.path)).count == storage.count else { throw OperationFailure.message("Duplicate journal storage references.") }
        for entry in storage {
            guard registered.contains(entry.path), !entry.parent.isEmpty,
                  entry.removing != true || (entry.signature != nil && entry.pendingTrash == nil && entry.trashedAt == nil),
                  entry.signature.map({ $0.count == 64 && $0.allSatisfy(\.isHexDigit) }) ?? true,
                  entry.trashedAt.map({ $0.hasPrefix("/") }) ?? true else {
                throw OperationFailure.message("Invalid retained storage identity.")
            }
        }
        return (loaded, digest, logMatches)
    }

    func status() -> (Bool, Bool, [OperationsRecovery], String?) {
        let recovery = journal.records.filter { !$0.isFinished }
            .map { OperationsRecovery(id: $0.id, title: $0.title, detail: $0.error ?? "Interrupted operation. Review and roll back its validated changes.") }
        let clearing = journal.clearingHistory == true
        return (!clearing && journal.records.contains { $0.state == "committed" },
                !clearing && journal.records.contains { $0.state == "undone" }, recovery,
                loadError ?? (clearing ? "History cleanup was interrupted. Retry Clear File Operation History; completed Trash moves are retained in the journal." : nil))
    }

    /// Appends the change since the last write to the log; the first line names the snapshot the log extends.
    private func persist() throws {
        if let loadError { throw OperationFailure.message(loadError) }
        var data = logStarted ? Data() : try JSONEncoder().encode(snapshotDigest) + [0x0A]
        data += try JSONEncoder().encode(JournalPatch(from: persisted, to: journal)) + [0x0A]
        let fd = open(logURL.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | (logStarted ? 0 : O_TRUNC), 0o600)
        guard fd >= 0 else { throw OperationFailure.message("Cannot open the operations journal log: \(String(cString: strerror(errno)))") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let start = lseek(fd, 0, SEEK_END)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            _ = ftruncate(fd, start) // never leave a half line for the next append to extend
            throw error
        }
        if !logStarted { syncDirectory() }
        logStarted = true
        persisted = journal
    }

    /// Undo reaches back this many operations; older records that hold no undo storage and no Trash item
    /// are dropped so each load and compaction stays small. Undone records are kept so Redo order holds.
    static let historyLimit = 500
    static func pruned(_ records: [OperationRecord]) -> [OperationRecord] {
        let cut = records.count - historyLimit
        guard cut > 0 else { return records }
        return records.enumerated().filter { index, record in
            index >= cut || !record.isFinished || record.state == "undone" || !record.artifacts.isEmpty
                || record.moves.contains { $0.trashBookmark != nil && $0.applied }
        }.map(\.element)
    }

    /// Folds the log into a fresh snapshot: one full write per operation instead of one per step.
    private func compact() throws {
        guard logStarted else { return }
        // Prune only when memory matches disk, so a change whose write failed is never published here.
        if journal == persisted { journal.records = Self.pruned(journal.records); persisted = journal }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(persisted)
        try data.write(to: journalURL, options: .atomic)
        let handle = try FileHandle(forWritingTo: journalURL)
        try handle.synchronize()
        try handle.close()
        syncDirectory()
        // From here the log's header no longer matches, so a crash before truncation cannot replay it twice.
        snapshotDigest = Self.digest(data)
        logStarted = false
        _ = truncate(logURL.path, 0)
    }

    private func syncDirectory() {
        let fd = open(journalURL.deletingLastPathComponent().path, O_RDONLY)
        if fd >= 0 { _ = fsync(fd); close(fd) }
    }

    private func exists(_ url: URL) -> Bool {
        (try? fm.attributesOfItem(atPath: url.path)) != nil
    }

    private func parentIdentity(_ url: URL) throws -> String {
        let parent = try OperationParent(of: url)
        defer { close(parent.descriptor) }
        return parent.identity
    }

    static func validName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains(":"), !name.contains("\0"), name.utf8.count <= 255 else {
            throw OperationFailure.message("Enter a nonempty file name without /, :, or null characters (maximum 255 UTF-8 bytes).")
        }
    }

    private func local(_ url: URL) throws {
        guard url.isFileURL else { throw OperationFailure.message("Only local file URLs are supported.") }
        var info = stat()
        if lstat(url.path, &info) == 0, CloudLocations.isPlaceholder(info) {
            throw OperationFailure.message("Cloud-only item must be downloaded before use: \(url.path)")
        }
        let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        if values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus == .notDownloaded {
            throw OperationFailure.message("Download \(url.lastPathComponent) in its cloud provider before changing or copying it.")
        }
        if url.lastPathComponent.hasPrefix("."), url.pathExtension == "icloud" {
            throw OperationFailure.message("Cloud placeholder \(url.lastPathComponent) must be downloaded first.")
        }
    }

    private func children(_ url: URL) throws -> [URL] {
        return try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            .filter { !ownedArtifactNames.contains($0.lastPathComponent) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func kind(_ url: URL) throws -> FileAttributeType {
        guard let type = try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType else { throw OperationFailure.message("Cannot identify \(url.path)") }
        return type
    }

    // Hash names, contents, links, dates, permissions and extended attributes without following symbolic links.
    // `contents: false` hashes file IDs and sizes instead of bytes and never descends into cloud placeholders:
    // a rename keeps the file ID, and an edit changes the size, date or ID (atomic saves write a new file).
    private func signature(_ url: URL, control: OperationControl, includeArtifacts: Bool = false, contents: Bool = true) async throws -> String {
        var hash = SHA256()
        func append(_ text: String) { hash.update(data: Data(text.utf8)); hash.update(data: Data([0])) }
        func walk(_ item: URL, relative: String) async throws {
            try await control.checkpoint()
            if contents { try local(item) }
            let attrs = try fm.attributesOfItem(atPath: item.path)
            let type = try kind(item)
            append(relative); append(type.rawValue)
            var info = stat()
            let placeholder = lstat(item.path, &info) == 0 && CloudLocations.isPlaceholder(info)
            if !contents { append(String(describing: attrs[.systemFileNumber] ?? "")) }
            append(String(describing: attrs[.posixPermissions] ?? ""))
            if type != .typeDirectory { append(String((attrs[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0)) }
            if type == .typeSymbolicLink {
                append(try fm.destinationOfSymbolicLink(atPath: item.path))
            } else if type == .typeDirectory {
                let entries: [URL]
                if includeArtifacts {
                    entries = try fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil).sorted { $0.lastPathComponent < $1.lastPathComponent }
                } else { entries = contents || !placeholder ? try children(item) : [] }
                for child in entries { try await walk(child, relative: relative + "/" + child.lastPathComponent) }
            } else if type == .typeRegular && !contents {
                append(String(describing: attrs[.size] ?? ""))
            } else if type == .typeRegular {
                let input = try FileHandle(forReadingFrom: item)
                append(String(describing: attrs[.size] ?? ""))
                defer { try? input.close() }
                while let data = try input.read(upToCount: 1_048_576), !data.isEmpty {
                    try await control.checkpoint(); hash.update(data: data)
                }
            } else { throw OperationFailure.message("Special files, devices, and sockets are not supported: \(item.path)") }
            let length = listxattr(item.path, nil, 0, XATTR_NOFOLLOW)
            guard length >= 0 else { throw OperationFailure.message("Cannot inspect extended attributes: \(item.path)") }
            if length > 0 {
                var buffer = [CChar](repeating: 0, count: length)
                let read = listxattr(item.path, &buffer, length, XATTR_NOFOLLOW)
                guard read == length else { throw OperationFailure.message("Extended attributes changed while reading \(item.path)") }
                let names = buffer.split(separator: 0).map { String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }.sorted()
                // System-owned security attributes: macOS adds provenance to new files and macl to items it moves
                // into the Trash (sometimes a moment later), and copyfile cannot transfer either.
                for name in names where name != "com.apple.provenance" && name != "com.apple.macl" {
                    let size = getxattr(item.path, name, nil, 0, 0, XATTR_NOFOLLOW)
                    guard size >= 0 else { throw OperationFailure.message("Cannot read attribute \(name) on \(item.path)") }
                    var data = Data(count: size)
                    let result = data.withUnsafeMutableBytes { getxattr(item.path, name, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
                    guard result == size else { throw OperationFailure.message("Attribute changed while reading \(item.path)") }
                    append(name); append(String(size)); hash.update(data: data)
                }
            }
        }
        try await walk(url, relative: "")
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func stage(in parent: URL, record: Int) throws -> URL {
        try local(parent)
        guard try kind(parent) == .typeDirectory else { throw OperationFailure.message("Destination is not a directory: \(parent.path)") }
        let root = parent.appendingPathComponent(".FinderPlus-" + UUID().uuidString, isDirectory: true)
        let heldParent = try OperationParent(of: root)
        defer { close(heldParent.descriptor) }
        guard !exists(root) else { throw OperationFailure.message("Staging path already exists.") }
        journal.records[record].artifacts.append(root.path)
        ownedArtifactNames.insert(root.lastPathComponent)
        try persist()
        try heldParent.validate(root)
        guard mkdirat(heldParent.descriptor, root.lastPathComponent, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let identity = try heldParent.leaf(root)
        if journal.storage == nil { journal.storage = [] }
        journal.storage!.append(OperationStorage(path: root.path, device: UInt64(UInt32(bitPattern: identity.st_dev)), inode: identity.st_ino, owner: getuid(), parent: heldParent.identity))
        try persist()
        try heldParent.validate(root)
        return root.appendingPathComponent("item")
    }

    private func restoreStorage(for destination: String, record: Int) throws {
        let root = URL(fileURLWithPath: destination).deletingLastPathComponent()
        guard let parent = journal.records[record].releasedStorage?[root.path] else { return }
        guard try parentIdentity(root) == parent, try OperationSnapshot.capture(root) == nil else {
            throw OperationFailure.message("Released staging location or its parent changed; Undo left current files untouched: \(root.path)")
        }
        let fresh = try stage(in: root.deletingLastPathComponent(), record: record).deletingLastPathComponent()
        let identity = try parentIdentity(fresh.appendingPathComponent("item"))
        for index in journal.records[record].moves.indices {
            if pathIsWithin(journal.records[record].moves[index].from, root.path) {
                journal.records[record].moves[index].from = fresh.path + String(journal.records[record].moves[index].from.dropFirst(root.path.count))
                journal.records[record].moves[index].fromParent = identity
            }
            if pathIsWithin(journal.records[record].moves[index].to, root.path) {
                journal.records[record].moves[index].to = fresh.path + String(journal.records[record].moves[index].to.dropFirst(root.path.count))
                journal.records[record].moves[index].toParent = identity
            }
        }
        journal.records[record].releasedStorage?[root.path] = nil
        try persist()
    }

    /// Journal the removal before rmdir, which cannot remove nonempty storage even if it changes.
    private func cleanupEmptyStorage(_ record: Int? = nil, pendingOnly: Bool = false) async throws {
        let control = OperationControl()
        for entry in journal.storage ?? [] where entry.trashedAt == nil && entry.pendingTrash == nil {
            let eligible: Bool
            if let record { eligible = journal.records[record].artifacts.contains(entry.path) }
            else {
                eligible = journal.records.contains { $0.artifacts.contains(entry.path) } &&
                    journal.records.allSatisfy { $0.isFinished || !$0.artifacts.contains(entry.path) }
            }
            guard entry.removing == true || (!pendingOnly && eligible) else { continue }
            let url = URL(fileURLWithPath: entry.path)
            let identity: OperationSnapshot?
            do { identity = try OperationSnapshot.capture(url) }
            catch {
                if entry.removing == true { throw error }
                continue
            }
            if let identity {
                do {
                    guard identity.type == FileAttributeType.typeDirectory.rawValue else {
                        throw OperationFailure.message("Staging storage is no longer a directory: \(entry.path)")
                    }
                    guard try fm.contentsOfDirectory(atPath: entry.path).isEmpty else {
                        if entry.removing == true { throw OperationFailure.message("Storage changed during empty-folder cleanup: \(entry.path)") }
                        continue
                    }
                    try await validateStorage(entry, at: url, checkParent: true, control: control)
                } catch {
                    if entry.removing == true { throw error }
                    continue // Changed or unsealed storage is never eligible for automatic removal.
                }
                guard let index = journal.storage?.firstIndex(where: { $0.path == entry.path }) else { continue }
                let heldParent = try OperationParent(of: url, expected: entry.parent)
                defer { close(heldParent.descriptor) }
                journal.storage![index].removing = true
                try persist()
                try heldParent.validate(url)
                guard try OperationSnapshot.capture(url) == identity else {
                    throw OperationFailure.message("Staging storage changed before empty-folder cleanup: \(entry.path)")
                }
                guard unlinkat(heldParent.descriptor, url.lastPathComponent, AT_REMOVEDIR) == 0 else {
                    throw OperationFailure.message("Cannot remove empty staging folder: \(entry.path): \(String(cString: strerror(errno)))")
                }
                try heldParent.validate(url)
            } else {
                guard entry.removing == true else { continue }
                guard try parentIdentity(url) == entry.parent else {
                    throw OperationFailure.message("Storage parent changed during cleanup; journal retained: \(entry.path)")
                }
            }
            for owner in journal.records.indices where journal.records[owner].artifacts.contains(entry.path) {
                if journal.records[owner].releasedStorage == nil { journal.records[owner].releasedStorage = [:] }
                journal.records[owner].releasedStorage![entry.path] = entry.parent
                journal.records[owner].artifacts.removeAll { $0 == entry.path }
            }
            journal.storage?.removeAll { $0.path == entry.path }
            ownedArtifactNames.remove(url.lastPathComponent)
            try persist()
        }
    }

    private func copyTree(_ source: URL, _ destination: URL, control: OperationControl, progress: Progress) async throws {
        try await control.checkpoint()
        try local(source)
        let type = try kind(source)
        if type == .typeDirectory {
            try fm.createDirectory(at: destination, withIntermediateDirectories: false)
            for child in try children(source) {
                try await copyTree(child, destination.appendingPathComponent(child.lastPathComponent), control: control, progress: progress)
            }
        } else if type == .typeSymbolicLink {
            try fm.createSymbolicLink(atPath: destination.path, withDestinationPath: fm.destinationOfSymbolicLink(atPath: source.path))
        } else if type == .typeRegular, clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0 {
            // Same APFS volume: a clone is instant and shares blocks until either copy changes.
            await control.addCopied(Int(try fm.attributesOfItem(atPath: source.path)[.size] as? UInt64 ?? 0))
            await progress(0.9, "Copying " + source.lastPathComponent)
        } else if type == .typeRegular {
            guard fm.createFile(atPath: destination.path, contents: nil) else { throw OperationFailure.message("Cannot create staging file: \(destination.path)") }
            let input = try FileHandle(forReadingFrom: source)
            let output = try FileHandle(forWritingTo: destination)
            defer { try? input.close(); try? output.close() }
            let size = try fm.attributesOfItem(atPath: source.path)[.size] as? Double ?? 0
            var copied = 0.0
            var lastUpdate = -Double.infinity
            while let data = try input.read(upToCount: 1_048_576), !data.isEmpty {
                try await control.checkpoint()
                try output.write(contentsOf: data)
                copied += Double(data.count)
                await control.addCopied(data.count)
                let now = Date.timeIntervalSinceReferenceDate
                if now - lastUpdate >= 0.05 || copied == size {
                    await progress(size > 0 ? min(0.9, copied / size * 0.9) : 0, "Copying " + source.lastPathComponent)
                    lastUpdate = now
                }
            }
            try output.synchronize()
        } else { throw OperationFailure.message("Cannot copy special file: \(source.path)") }
        let flags = copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW)
        guard copyfile(source.path, destination.path, nil, flags) == 0 else { throw OperationFailure.message("Cannot preserve metadata for \(source.path): \(String(cString: strerror(errno)))") }
    }

    /// Initial moves reuse the fingerprint and leaf metadata captured together by move().
    private func apply(_ record: Int, _ index: Int, forward: Bool, control: OperationControl, fingerprinted: stat? = nil) async throws {
        try await control.checkpoint()
        var step = journal.records[record].moves[index]
        guard step.applied != forward else { return }
        let source = URL(fileURLWithPath: forward ? step.from : step.to)
        let sourceParent = try OperationParent(of: source, expected: forward ? step.fromParent : step.toParent)
        defer { close(sourceParent.descriptor) }
        let before = try fingerprinted ?? sourceParent.leaf(source)
        if fingerprinted == nil {
            guard try await signature(source, control: control, contents: step.metadataOnly != true) == step.signature else { throw OperationFailure.message("File changed since this operation; refusing to overwrite it: \(source.path)") }
        }
        try restoreStorage(for: forward ? step.to : step.from, record: record)
        step = journal.records[record].moves[index]
        let destination = URL(fileURLWithPath: forward ? step.to : step.from)
        let nativeTrash = forward && step.trashBookmark != nil
        let destinationParent = try OperationParent(of: destination, expected: nativeTrash ? nil : (forward ? step.toParent : step.fromParent))
        defer { close(destinationParent.descriptor) }
        guard !exists(destination) else { throw OperationFailure.message("Refusing to overwrite or recover changed paths: \(source.path) → \(destination.path)") }
        for entry in journal.storage ?? [] where entry.signature != nil && entry.trashedAt == nil {
            if pathIsWithin(source.path, entry.path) || pathIsWithin(destination.path, entry.path) {
                try await validateStorage(entry, at: URL(fileURLWithPath: entry.path), checkParent: true, control: control)
            }
        }
        journal.records[record].pending = index
        journal.records[record].pendingForward = forward
        try persist()
        do {
            try sourceParent.validate(source)
            try destinationParent.validate(destination)
            try sourceParent.validate(source, unchanged: before)
        } catch {
            journal.records[record].pending = nil // No filesystem mutation has been attempted.
            try persist()
            throw error
        }
        if nativeTrash {
            // Native Trash preserves system metadata/bookmarks but has no descriptor-relative API.
            var result: NSURL?
            try fm.trashItem(at: source, resultingItemURL: &result)
            guard let result else { throw OperationFailure.message("Trash did not return a recoverable file location.") }
            step.to = (result as URL).path
            step.toParent = try parentIdentity(result as URL)
            journal.records[record].moves[index] = step
            try persist() // Retain the observed Trash location even if the identity check below refuses it.
        } else {
            do { try sourceParent.rename(source, to: destination, parent: destinationParent) }
            catch let error as POSIXError {
                if error.code == .EEXIST {
                    try sourceParent.validate(source)
                    try destinationParent.validate(destination)
                    try sourceParent.validate(source, unchanged: before)
                    journal.records[record].pending = nil
                    try persist()
                } // Other syscall errors retain pending evidence until reconciliation proves the outcome.
                throw error
            }
            // Keep a pending recovery record if the original paths stopped naming the pinned parents.
            try sourceParent.validate(source)
            try destinationParent.validate(destination)
        }
        let moved = URL(fileURLWithPath: forward ? step.to : step.from)
        let movedParent = nativeTrash ? try OperationParent(of: moved, expected: step.toParent) : destinationParent
        defer { if nativeTrash { close(movedParent.descriptor) } }
        let after = try movedParent.leaf(moved)
        guard after.st_dev == before.st_dev, after.st_ino == before.st_ino else {
            throw OperationFailure.message("Source identity changed at the move boundary. Journal retained for manual recovery: \(moved.path)")
        }
        step.applied = forward
        try storageMoved(from: source, to: URL(fileURLWithPath: forward ? step.to : step.from))
        journal.records[record].moves[index] = step
        journal.records[record].pending = nil
        try persist()
    }

    private func move(_ source: URL, _ destination: URL, record: Int, control: OperationControl, trash: Bool = false) async throws {
        if try kind(source) == .typeDirectory {
            let retained = journal.records.flatMap(\.artifacts).contains { pathIsWithin($0, source.path) && exists(URL(fileURLWithPath: $0)) }
            guard !retained else { throw OperationFailure.message("This folder contains retained FinderPlus undo storage. Move its contents instead, or leave the folder in place while this undo history is needed: \(source.path)") }
        }
        let sourceParent = try OperationParent(of: source)
        defer { close(sourceParent.descriptor) }
        let destinationParent = try parentIdentity(destination)
        let before = try sourceParent.leaf(source)
        let fingerprint = try await signature(source, control: control, contents: false)
        try sourceParent.validate(source)
        try sourceParent.validate(source, unchanged: before)
        var step = OperationMove(from: source.path, to: destination.path, signature: fingerprint, fromParent: sourceParent.identity, toParent: destinationParent, metadataOnly: true)
        if trash { step.trashBookmark = try source.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) }
        journal.records[record].moves.append(step)
        try persist()
        try await apply(record, journal.records[record].moves.count - 1, forward: true, control: control, fingerprinted: before)
    }

    private func unique(_ destination: URL) -> URL {
        if !exists(destination) { return destination }
        let parent = destination.deletingLastPathComponent()
        let ext = destination.pathExtension
        let stem = ext.isEmpty ? destination.lastPathComponent : destination.deletingPathExtension().lastPathComponent
        var number = 2
        while true {
            let name = stem + " copy" + (number == 2 ? "" : " \(number - 1)") + (ext.isEmpty ? "" : "." + ext)
            let candidate = parent.appendingPathComponent(name)
            if !exists(candidate) { return candidate }
            number += 1
        }
    }

    private func preview(_ source: URL, _ destination: URL) throws -> String {
        var sourceCount = 0, destinationCount = 0, collisions = 0
        func count(_ item: URL) throws -> Int {
            if try kind(item) != .typeDirectory { return 1 }
            return try children(item).reduce(1) { try $0 + count($1) }
        }
        sourceCount = try count(source); destinationCount = try count(destination)
        if try kind(source) == .typeDirectory, try kind(destination) == .typeDirectory {
            let names = Set(try children(destination).map(\.lastPathComponent))
            collisions = try children(source).filter { names.contains($0.lastPathComponent) }.count
        }
        return "Source: \(source.path) (\(sourceCount) items)\nDestination: \(destination.path) (\(destinationCount) items)\nMerge keeps unmatched items and reviews each name conflict; \(collisions) immediate names overlap. Replace retains the entire old item for validated Undo."
    }

    private func transfer(_ source: URL, _ requested: URL, moving: Bool, record: Int, control: OperationControl, review: Review, progress: Progress, sourceStorage: URL? = nil) async throws {
        try await control.checkpoint()
        let canonicalSource = source.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalDestination = requested.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(requested.lastPathComponent).standardizedFileURL.path
        guard !pathIsWithin(canonicalDestination, canonicalSource) else { throw OperationFailure.message("An item cannot be copied or moved into itself: \(source.path)") }
        var destination = requested
        var approvedDestination: String?
        if exists(destination) {
            let merge = try kind(source) == .typeDirectory && kind(destination) == .typeDirectory
            let choice = await review(OperationConflict(source: source, destination: destination, canMerge: merge, preview: try preview(source, destination)))
            switch choice {
            case .cancel: throw CancellationError()
            case .skip: return
            case .keepBoth: destination = unique(destination)
            case .replace: approvedDestination = try await signature(destination, control: control)
            case .merge:
                guard merge else { throw OperationFailure.message("Only two directories can be merged.") }
                for child in try children(source) {
                    try await transfer(child, destination.appendingPathComponent(child.lastPathComponent), moving: moving, record: record, control: control, review: review, progress: progress, sourceStorage: sourceStorage ?? source.deletingLastPathComponent())
                }
                // Skipped files stay in the source; only an empty source directory is moved to undo storage.
                if moving, try children(source).isEmpty {
                    let held = try stage(in: sourceStorage ?? source.deletingLastPathComponent(), record: record)
                    try await move(source, held, record: record, control: control)
                }
                return
            }
        }
        // Same disk: a journaled rename is instant and needs no space. Copying is for moves between disks.
        if moving, approvedDestination == nil,
           try OperationSnapshot.capture(source)?.device == OperationSnapshot.capture(destination.deletingLastPathComponent().resolvingSymlinksInPath())?.device {
            try await move(source, destination, record: record, control: control)
            return
        }
        try local(source) // a rename never reads the item; a copy does
        let staged = try stage(in: destination.deletingLastPathComponent(), record: record)
        try await copyTree(source, staged, control: control, progress: progress)
        await progress(0.92, "Verifying " + source.lastPathComponent)
        let verified = try await signature(source, control: control)
        guard try await signature(staged, control: control) == verified else {
            throw OperationFailure.message("Verification failed or source changed. Original and staged data were retained: \(source.path)")
        }
        guard exists(destination) == (approvedDestination != nil) else {
            throw OperationFailure.message("Destination appeared or disappeared while copying. Retry to review the current conflict; staged data was retained.")
        }
        if exists(destination) {
            guard let approvedDestination, try await signature(destination, control: control) == approvedDestination else {
                throw OperationFailure.message("Destination changed after conflict review. No replacement was made; retry to review it again.")
            }
            let held = try stage(in: destination.deletingLastPathComponent(), record: record)
            try await move(destination, held, record: record, control: control)
        }
        try await move(staged, destination, record: record, control: control)
        if moving {
            guard try await signature(source, control: control) == verified else { throw OperationFailure.message("Source changed after copying; original retained.") }
            // Between disks the original goes to the Trash, so emptying it frees the space; Undo restores it from there.
            // Volumes without a Trash (network shares) keep it in hidden undo storage as before.
            if (try? fm.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: source, create: true)) != nil {
                try await move(source, URL(fileURLWithPath: "/.FinderPlus-trash-" + UUID().uuidString), record: record, control: control, trash: true)
            } else {
                let held = try stage(in: sourceStorage ?? source.deletingLastPathComponent(), record: record)
                try await move(source, held, record: record, control: control)
            }
        }
    }

    private func folder(_ parent: URL, _ name: String, record: Int, control: OperationControl) async throws {
        try Self.validName(name)
        let destination = parent.appendingPathComponent(name, isDirectory: true)
        guard !exists(destination) else { throw OperationFailure.message("An item already exists: \(destination.path)") }
        let staged = try stage(in: parent, record: record)
        try fm.createDirectory(at: staged, withIntermediateDirectories: false)
        try await move(staged, destination, record: record, control: control)
    }

    private func ensureParent(_ url: URL, record: Int, control: OperationControl) async throws {
        if exists(url) {
            guard try kind(url) == .typeDirectory else { throw OperationFailure.message("Not a folder: \(url.path)") }
            try local(url)
            return
        }
        let parent = url.deletingLastPathComponent()
        guard parent != url else { throw OperationFailure.message("No existing parent for \(url.path)") }
        try await ensureParent(parent, record: record, control: control)
        try await folder(parent, url.lastPathComponent, record: record, control: control)
    }

    private static func historyRevision(_ value: OperationJournal) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return digest(try encoder.encode(value))
    }

    func historyScope() throws -> OperationHistoryScope {
        if let loadError { throw OperationFailure.message(loadError) }
        let current = try Self.readJournal(journalURL).0
        return OperationHistoryScope(revision: try Self.historyRevision(current),
                                     paths: Array(Set(current.records.flatMap(\.artifacts))).sorted(),
                                     recordCount: current.records.count)
    }

    private func storageMoved(from source: URL, to destination: URL) throws {
        guard var storage = journal.storage else { return }
        var relocated: [String: String] = [:]
        for index in storage.indices {
            let old = storage[index].path
            if pathIsWithin(old, source.path) {
                let new = destination.path + String(old.dropFirst(source.path.count))
                storage[index].path = new
                storage[index].parent = try parentIdentity(URL(fileURLWithPath: new))
                relocated[old] = new
            }
            let root = storage[index].path
            if pathIsWithin(source.path, root) || pathIsWithin(destination.path, root) {
                storage[index].signature = nil
            }
        }
        journal.storage = storage
        for record in journal.records.indices {
            journal.records[record].artifacts = journal.records[record].artifacts.map { relocated[$0] ?? $0 }
        }
    }

    private func validateStorage(_ entry: OperationStorage, at url: URL, checkParent: Bool, control: OperationControl) async throws {
        let parentMatches: Bool
        if checkParent { parentMatches = try parentIdentity(url) == entry.parent }
        else { parentMatches = true }
        guard let identity = try OperationSnapshot.capture(url),
              identity.type == FileAttributeType.typeDirectory.rawValue,
              identity.device == entry.device, identity.inode == entry.inode,
              identity.owner == entry.owner, entry.owner == getuid(),
              parentMatches else {
            throw OperationFailure.message("Retained storage was replaced, moved, or is a symbolic link. Nothing at this path will be removed: \(url.path)")
        }
        guard let expected = entry.signature,
              try await signature(url, control: control, includeArtifacts: true) == expected else {
            throw OperationFailure.message("Retained storage contains changed or unverified data. History was kept; inspect this folder manually: \(url.path)")
        }
    }

    private func sealStorage() async throws {
        guard var storage = journal.storage else { return }
        let control = OperationControl()
        for index in storage.indices where storage[index].signature == nil && storage[index].trashedAt == nil {
            let url = URL(fileURLWithPath: storage[index].path)
            guard let identity = try OperationSnapshot.capture(url),
                  identity.type == FileAttributeType.typeDirectory.rawValue,
                  identity.device == storage[index].device, identity.inode == storage[index].inode,
                  identity.owner == storage[index].owner, storage[index].owner == getuid(),
                  try parentIdentity(url) == storage[index].parent else {
                throw OperationFailure.message("Staging storage changed identity; retaining its journal for manual recovery: \(url.path)")
            }
            storage[index].signature = try await signature(url, control: control, includeArtifacts: true)
        }
        journal.storage = storage
    }

    private func markStorageTrashed(_ index: Int, destination: URL) {
        guard var storage = journal.storage else { return }
        let root = storage[index].path
        for item in storage.indices where pathIsWithin(storage[item].path, root) {
            storage[item].trashedAt = destination.path + String(storage[item].path.dropFirst(root.count))
            storage[item].pendingTrash = nil
        }
        journal.storage = storage
    }

    private func clearHistory(_ scope: OperationHistoryScope, control: OperationControl) async throws {
        guard try Self.historyRevision(journal) == scope.revision else {
            throw OperationFailure.message("File history changed after confirmation. Review Clear History again.")
        }
        guard !journal.records.contains(where: { !$0.isFinished }) else {
            throw OperationFailure.message("Resolve interrupted operations before clearing history.")
        }
        try await cleanupEmptyStorage(pendingOnly: true)
        let registered = Set(journal.records.flatMap(\.artifacts))
        let entries = journal.storage ?? []
        for path in registered where !entries.contains(where: { $0.path == path }) {
            if exists(URL(fileURLWithPath: path)) {
                throw OperationFailure.message("This older or interrupted storage has no validated ownership record. History was kept; inspect it manually: \(path)")
            }
        }
        guard entries.allSatisfy({ registered.contains($0.path) }),
              Set(entries.map(\.path)).count == entries.count else { throw OperationFailure.message("History storage references are inconsistent; journal was retained.") }
        // Recover a crash between the native Trash operation and its journal update.
        for index in entries.indices where journal.storage![index].trashedAt == nil {
            let entry = journal.storage![index]
            let url = URL(fileURLWithPath: entry.path)
            if let bookmark = entry.pendingTrash, !exists(url) {
                var stale = false
                let moved = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale)
                guard moved.path != url.path else { throw OperationFailure.message("Cannot locate interrupted history cleanup. Journal was retained.") }
                try await validateStorage(entry, at: moved, checkParent: false, control: control)
                markStorageTrashed(index, destination: moved)
                try persist()
            }
        }
        // Validate every root, including nested storage, before moving any of them.
        for entry in journal.storage ?? [] where entry.trashedAt == nil {
            try await validateStorage(entry, at: URL(fileURLWithPath: entry.path), checkParent: true, control: control)
        }
        try await control.checkpoint()
        journal.clearingHistory = true
        try persist()
        let finish = OperationControl()
        let pending = (journal.storage ?? []).filter { $0.trashedAt == nil }
        let roots = pending.filter { entry in !pending.contains { other in entry.path != other.path && pathIsWithin(entry.path, other.path) } }
        for root in roots {
            guard let index = journal.storage?.firstIndex(where: { $0.path == root.path }) else { throw OperationFailure.message("History storage changed unexpectedly.") }
            let url = URL(fileURLWithPath: root.path)
            let heldParent = try OperationParent(of: url, expected: root.parent)
            defer { close(heldParent.descriptor) }
            let before = try heldParent.leaf(url)
            try await validateStorage(root, at: url, checkParent: true, control: finish)
            journal.storage![index].pendingTrash = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            try persist()
            try heldParent.validate(url)
            try heldParent.validate(url, unchanged: before)
            var result: NSURL?
            try fm.trashItem(at: url, resultingItemURL: &result)
            guard let result else { throw OperationFailure.message("Trash returned no storage location. Journal was retained for recovery.") }
            markStorageTrashed(index, destination: result as URL)
            try persist()
        }
        try compact() // the backup below must hold the full journal, not a snapshot behind its log
        let previous = journal
        let backup = journalURL.deletingLastPathComponent().appendingPathComponent("history-cleanup-" + UUID().uuidString + ".json")
        try Data(contentsOf: journalURL).write(to: backup, options: .withoutOverwriting)
        let backupHandle = try FileHandle(forWritingTo: backup)
        try backupHandle.synchronize()
        try backupHandle.close()
        journal = OperationJournal()
        do {
            try persist()
            try fm.removeItem(at: backup)
            ownedArtifactNames.removeAll()
        } catch {
            journal = previous
            try? persist()
            throw OperationFailure.message("History reset failed. Its recovery journal is retained at \(backup.path): \(error.localizedDescription)")
        }
    }

    private func archiveTool(_ executable: String, arguments: [String], logURL: URL, control: OperationControl) async throws {
        try await control.checkpoint()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        guard fm.createFile(atPath: logURL.path, contents: nil) else { throw OperationFailure.message("Cannot create archive diagnostic log.") }
        let log = try FileHandle(forWritingTo: logURL)
        defer { try? log.close() }
        process.standardError = log
        process.standardOutput = log
        try process.run()
        do {
            while process.isRunning {
                _ = kill(process.processIdentifier, SIGSTOP)
                try await control.checkpoint()
                _ = kill(process.processIdentifier, SIGCONT)
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        } catch {
            _ = kill(process.processIdentifier, SIGCONT)
            process.terminate()
            process.waitUntilExit()
            throw error
        }
        guard process.terminationStatus == 0 else {
            let input = try FileHandle(forReadingFrom: logURL)
            defer { try? input.close() }
            let data = try input.read(upToCount: 16_384) ?? Data()
            throw OperationFailure.message("Archive tool failed: " + (String(data: data, encoding: .utf8) ?? executable))
        }
    }

    private func reconcilePending(_ record: Int, control: OperationControl) async throws {
        guard let index = journal.records[record].pending else { return }
        var step = journal.records[record].moves[index]
        let forward = journal.records[record].pendingForward
        let source = URL(fileURLWithPath: forward ? step.from : step.to)
        if forward, let data = step.trashBookmark, !exists(source), !exists(URL(fileURLWithPath: step.to)) {
            var stale = false
            let resolved = try URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale)
            guard resolved.path != source.path, exists(resolved) else { throw OperationFailure.message("Cannot resolve the interrupted Trash item. Restore it manually in Finder before retrying.") }
            step.to = resolved.path
            step.toParent = try parentIdentity(resolved)
        }
        let destination = URL(fileURLWithPath: forward ? step.to : step.from)
        let sourceParent = try OperationParent(of: source, expected: forward ? step.fromParent : step.toParent)
        defer { close(sourceParent.descriptor) }
        let destinationParent = try OperationParent(of: destination, expected: forward ? step.toParent : step.fromParent)
        defer { close(destinationParent.descriptor) }
        let contents = step.metadataOnly != true
        if exists(source), !exists(destination), try await signature(source, control: control, contents: contents) == step.signature {
            step.applied = !forward
        } else if !exists(source), exists(destination), try await signature(destination, control: control, contents: contents) == step.signature {
            step.applied = forward
        } else { throw OperationFailure.message("Interrupted step has changed or ambiguous files. No recovery changes were made to this step.") }
        try sourceParent.validate(source)
        try destinationParent.validate(destination)
        if step.applied == forward { try storageMoved(from: source, to: destination) }
        journal.records[record].moves[index] = step
        journal.records[record].pending = nil
        try persist()
    }

    private func rollback(_ record: Int, finalState: String) async throws {
        let control = OperationControl()
        try await reconcilePending(record, control: control)
        for index in journal.records[record].moves.indices.reversed() where journal.records[record].moves[index].applied {
            try await apply(record, index, forward: false, control: control)
        }
        try await sealStorage()
        try await cleanupEmptyStorage(record)
        journal.records[record].state = finalState
        journal.records[record].error = nil
        try persist()
    }

    private func historyFailed(_ record: Int, previouslyApplied: Int, error: Error) async {
        try? await reconcilePending(record, control: OperationControl())
        if journal.records[record].pending == nil && journal.records[record].moves.reduce(0, { $0 + ($1.applied ? 1 : 0) }) == previouslyApplied {
            journal.records[record].state = "superseded"
            try? await sealStorage()
            try? await cleanupEmptyStorage(record)
        }
        journal.records[record].error = error.localizedDescription
        try? persist()
    }

    func execute(_ request: OperationRequest, id: UUID, title: String, control: OperationControl, review: Review, progress: Progress) async throws {
        if let loadError { throw OperationFailure.message(loadError) }
        let lockURL = journalURL.deletingLastPathComponent().appendingPathComponent("operations.lock")
        let lock = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw OperationFailure.message("Cannot open the operations journal lock.") }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)
            throw OperationFailure.message("Another FinderPlus process is performing a file operation. Wait for it to finish.")
        }
        defer { _ = flock(lock, LOCK_UN); close(lock) }
        try load()
        // Runs before the unlock above. If it fails, the log stays valid and the next load replays it.
        defer { try? compact() }
        if case .clearHistory(let scope) = request {
            await progress(0.05, "Verifying retained history storage")
            try await clearHistory(scope, control: control)
            await progress(1, "File history cleared")
            return
        }
        guard journal.clearingHistory != true else {
            throw OperationFailure.message("History cleanup is incomplete. Retry Clear File Operation History before starting another operation.")
        }
        try await cleanupEmptyStorage()
        if case .abandon(let recoveryID) = request {
            guard let index = journal.records.firstIndex(where: { $0.id == recoveryID }),
                  !journal.records[index].isFinished else {
                throw OperationFailure.message("This record no longer needs recovery.")
            }
            journal.records[index].state = "superseded"
            journal.records[index].error = "Recovery intentionally abandoned; current files and retained staging data were left untouched."
            try persist()
            return
        }
        if case .recover(let recoveryID) = request {
            guard let index = journal.records.firstIndex(where: { $0.id == recoveryID }) else { throw OperationFailure.message("Recovery record no longer exists.") }
            let state = journal.records[index].state
            do { try await rollback(index, finalState: ["undoing", "redoing"].contains(state) ? "undone" : "cancelled") }
            catch { journal.records[index].error = error.localizedDescription; try? persist(); throw error }
            return
        }
        guard !journal.records.contains(where: { !$0.isFinished }) else {
            throw OperationFailure.message("Finish the interrupted operation at the top of the File Operations window first (Roll Back or Keep As Is), then retry.")
        }
        if case .undo = request {
            guard let index = journal.records.lastIndex(where: { $0.state == "committed" }) else { return }
            let applied = journal.records[index].moves.reduce(0) { $0 + ($1.applied ? 1 : 0) }
            journal.records[index].state = "undoing"; try persist()
            do { try await rollback(index, finalState: "undone") }
            catch {
                await historyFailed(index, previouslyApplied: applied, error: error)
                throw error
            }
            return
        }
        if case .redo = request {
            guard let index = journal.records.firstIndex(where: { $0.state == "undone" }) else { return }
            let applied = journal.records[index].moves.reduce(0) { $0 + ($1.applied ? 1 : 0) }
            journal.records[index].state = "redoing"; try persist()
            do {
                for step in journal.records[index].moves.indices { try await apply(index, step, forward: true, control: control) }
                try await sealStorage()
                try await cleanupEmptyStorage(index)
                journal.records[index].state = "committed"; try persist()
            } catch {
                await historyFailed(index, previouslyApplied: applied, error: error)
                throw error
            }
            return
        }
        let userPaths: [URL]
        switch request {
        case .transfer(let urls, let parent, _), .archive(let urls, let parent), .alias(let urls, let parent):
            userPaths = urls + [parent]
        case .duplicate(let urls), .trash(let urls), .putBack(let urls): userPaths = urls
        case .rename(let changes): userPaths = changes.map { $0.0 }
        case .folder(let parent, _, let urls): userPaths = [parent] + urls
        case .synchronize(let copies): userPaths = copies.flatMap { [$0.source, $0.destination] }
        case .undo, .redo, .recover, .abandon, .clearHistory: userPaths = []
        }
        guard !userPaths.contains(where: { !ownedArtifactNames.isDisjoint(with: $0.pathComponents) }) else {
            throw OperationFailure.message("FinderPlus undo storage cannot be edited directly. Use Clear File Operation History to release it safely.")
        }
        journal.records.append(OperationRecord(id: id, title: title))
        let record = journal.records.count - 1
        try persist()
        do {
            switch request {
            case .transfer(let urls, let destination, let moving):
                for (index, source) in urls.enumerated() {
                    var target = destination.appendingPathComponent(source.lastPathComponent)
                    // Into its own folder: a copy goes beside it as "name copy" (like Finder); a move has nothing to do.
                    if destination.resolvingSymlinksInPath().standardizedFileURL.path == source.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path {
                        if moving { continue }
                        target = unique(target)
                    }
                    try await transfer(source, target, moving: moving, record: record, control: control, review: review, progress: progress)
                    await progress(Double(index + 1) / Double(max(1, urls.count)), source.lastPathComponent)
                }
            case .duplicate(let urls):
                for source in urls { try await transfer(source, unique(source), moving: false, record: record, control: control, review: review, progress: progress) }
            case .rename(let changes):
                var sources = Set<String>()
                var destinations = Set<String>()
                let all = Set(changes.map { $0.0.path })
                for (source, name) in changes {
                    guard sources.insert(source.standardizedFileURL.path).inserted,
                          !ancestorPaths(source.path).contains(where: all.contains) else {
                        throw OperationFailure.message("A batch rename cannot include duplicate sources or both a folder and its descendants.")
                    }
                    try Self.validName(name)
                    let destination = source.deletingLastPathComponent().appendingPathComponent(name)
                    guard destinations.insert(destination.path.lowercased()).inserted else { throw OperationFailure.message("Two renames have the same destination.") }
                    guard source.path == destination.path || !exists(destination) else { throw OperationFailure.message("Rename destination already exists: \(destination.path). Rename cycles and case-only renames are not supported.") }
                }
                for (source, name) in changes {
                    let destination = source.deletingLastPathComponent().appendingPathComponent(name)
                    if source.path != destination.path { try await move(source, destination, record: record, control: control) }
                }
            case .folder(let parent, let name, let urls):
                try await folder(parent, name, record: record, control: control)
                let destination = parent.appendingPathComponent(name, isDirectory: true)
                for source in urls {
                    try await transfer(source, destination.appendingPathComponent(source.lastPathComponent), moving: true,
                                       record: record, control: control, review: review, progress: progress)
                }
            case .trash(let urls):
                for source in urls { try await move(source, URL(fileURLWithPath: "/.FinderPlus-trash-" + UUID().uuidString), record: record, control: control, trash: true) }
            case .putBack(let urls):
                var restores: [(URL, URL)] = []
                for url in urls {
                    guard let step = journal.records.reversed().flatMap(\.moves).first(where: {
                        $0.trashBookmark != nil && $0.applied && URL(fileURLWithPath: $0.to).standardizedFileURL.path == url.standardizedFileURL.path
                    }) else { throw OperationFailure.message("No FinderPlus Trash record exists for \(url.path). Use Finder’s Put Back for items trashed by another app.") }
                    let original = URL(fileURLWithPath: step.from)
                    guard !exists(original), try await signature(url, control: control, contents: step.metadataOnly != true) == step.signature,
                          try parentIdentity(original) == step.fromParent else {
                        throw OperationFailure.message("The original location is occupied or changed, or the Trash item changed: \(url.path)")
                    }
                    restores.append((url, original))
                }
                for (url, original) in restores { try await move(url, original, record: record, control: control) }
            case .alias(let urls, let parent):
                for source in urls {
                    try local(source)
                    let staged = try stage(in: parent, record: record)
                    let data = try source.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
                    try URL.writeBookmarkData(data, to: staged)
                    try await move(staged, unique(parent.appendingPathComponent(source.lastPathComponent + " alias")), record: record, control: control)
                }
            case .archive(let urls, let parent):
                guard !urls.isEmpty else { break }
                let output = try stage(in: parent, record: record)
                let input = output.deletingLastPathComponent().appendingPathComponent("archive-input")
                try fm.createDirectory(at: input, withIntermediateDirectories: false)
                var names = Set<String>()
                for source in urls {
                    guard names.insert(source.lastPathComponent).inserted else { throw OperationFailure.message("Archive selections contain duplicate file names.") }
                    let copy = input.appendingPathComponent(source.lastPathComponent)
                    try await copyTree(source, copy, control: control, progress: progress)
                    let verified = try await signature(source, control: control)
                    guard try await signature(copy, control: control) == verified else { throw OperationFailure.message("Archive input verification failed.") }
                }
                let logURL = output.deletingLastPathComponent().appendingPathComponent("archive-errors")
                try await archiveTool("/usr/bin/ditto", arguments: ["-c", "-k", "--sequesterRsrc", input.path, output.path], logURL: logURL, control: control)
                await progress(0.95, "Checking ZIP integrity")
                try await archiveTool("/usr/bin/unzip", arguments: ["-t", "-qq", output.path], logURL: logURL, control: control)
                guard exists(output) else { throw OperationFailure.message("Archive tool produced no output.") }
                try await sealStorage()
                if let entry = journal.storage?.first(where: { $0.path == output.deletingLastPathComponent().path }) {
                    try await validateStorage(entry, at: output.deletingLastPathComponent(), checkParent: true, control: control)
                    try fm.removeItem(at: input)
                    try fm.removeItem(at: logURL)
                    if let index = journal.storage?.firstIndex(where: { $0.path == entry.path }) { journal.storage![index].signature = nil }
                }
                let name = urls.count == 1 ? urls[0].lastPathComponent + ".zip" : "Archive.zip"
                try await move(output, unique(parent.appendingPathComponent(name)), record: record, control: control)
            case .synchronize(let copies):
                for item in copies {
                    try item.validate()
                    try await ensureParent(item.destination.deletingLastPathComponent(), record: record, control: control)
                    // validate() just proved this is the destination the user reviewed, so replace it (kept for Undo)
                    // instead of asking again per file; folders that could merge still ask.
                    try await transfer(item.source, item.destination, moving: false, record: record, control: control,
                                       review: { conflict in conflict.canMerge ? await review(conflict) : .replace }, progress: progress)
                }
            case .undo, .redo, .recover, .abandon, .clearHistory: break
            }
            try await sealStorage()
            try await cleanupEmptyStorage(record)
            journal.records[record].state = journal.records[record].moves.isEmpty ? "cancelled" : "committed"
            if journal.records[record].state == "committed" {
                for index in journal.records.indices where journal.records[index].state == "undone" { journal.records[index].state = "superseded" }
            }
            try persist()
            await progress(1, "Completed")
        } catch {
            let original = error
            journal.records[record].error = error.localizedDescription
            try? persist()
            do { try await rollback(record, finalState: "cancelled") }
            catch {
                journal.records[record].state = "interrupted"
                let first = original.localizedDescription, rollback = error.localizedDescription
                journal.records[record].error = rollback == first ? "\(first) Rolling back failed for the same reason." : "\(first) Rolling back also failed: \(rollback)"
                try? persist()
                throw OperationFailure.message(journal.records[record].error!)
            }
            throw original
        }
    }

    /// Construct old-version and interrupted-cleanup journals without weakening production validation.
    func selfCheckStorageCleanup(in root: URL) async throws {
        let parent = root.appendingPathComponent("legacy-empty-storage")
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
        let control = OperationControl()
        let review: Review = { _ in .cancel }
        let progress: Progress = { _, _ in }
        journal.records.append(OperationRecord(id: UUID(), title: "Old committed folder"))
        try await folder(parent, "visible", record: 0, control: control)
        try await sealStorage()
        journal.records[0].state = "committed"
        try persist()
        try compact()
        let oldRoot = journal.records[0].artifacts[0]
        try await execute(.rename([(parent, "legacy-renamed")]), id: UUID(), title: "Unlock legacy parent", control: control, review: review, progress: progress)
        guard journal.records[0].artifacts.isEmpty, !exists(URL(fileURLWithPath: oldRoot)) else {
            throw OperationFailure.message("Operations self-check: legacy empty storage still locks its parent")
        }
        try await execute(.undo, id: UUID(), title: "Restore legacy parent", control: control, review: review, progress: progress)
        try await execute(.undo, id: UUID(), title: "Undo migrated folder", control: control, review: review, progress: progress)
        guard !exists(parent.appendingPathComponent("visible")), journal.records[0].artifacts.count == 1,
              journal.records[0].artifacts[0] != oldRoot else {
            throw OperationFailure.message("Operations self-check: migrated history cannot allocate fresh Undo storage")
        }
        try await execute(.redo, id: UUID(), title: "Redo migrated folder", control: control, review: review, progress: progress)
        for removedBeforeCrash in [false, true] {
            journal.records.append(OperationRecord(id: UUID(), title: "Interrupted empty cleanup", state: "committed"))
            let record = journal.records.count - 1
            let staged = try stage(in: parent, record: record).deletingLastPathComponent()
            try await sealStorage()
            let index = journal.storage!.firstIndex(where: { $0.path == staged.path })!
            journal.storage![index].removing = true
            try persist()
            try compact()
            if removedBeforeCrash {
                guard rmdir(staged.path) == 0 else { throw OperationFailure.message("Operations self-check: cannot stage interrupted rmdir") }
            }
            try await execute(.rename([]), id: UUID(), title: "Resume empty cleanup", control: control, review: review, progress: progress)
            guard !exists(staged), journal.records[record].artifacts.isEmpty,
                  journal.records[record].releasedStorage?[staged.path] != nil else {
                throw OperationFailure.message("Operations self-check: interrupted empty cleanup did not replay safely")
            }
        }
        journal.records.append(OperationRecord(id: UUID(), title: "Changed storage identity", state: "committed"))
        let record = journal.records.count - 1
        let staged = try stage(in: parent, record: record).deletingLastPathComponent()
        try await sealStorage()
        try persist()
        try compact()
        let saved = parent.appendingPathComponent("original-storage")
        try fm.moveItem(at: staged, to: saved)
        try fm.createDirectory(at: staged, withIntermediateDirectories: false)
        try await execute(.rename([]), id: UUID(), title: "Preserve replaced empty storage", control: control, review: review, progress: progress)
        guard exists(staged), exists(saved), journal.records[record].artifacts == [staged.path] else {
            throw OperationFailure.message("Operations self-check: replaced empty storage was removed")
        }
    }

    /// Force races between validation and the syscall, entirely inside the temporary self-check root.
    func selfCheckMoveBoundaries(in root: URL) async throws {
        let fixture = root.appendingPathComponent("move-boundaries")
        let sourceDirectory = fixture.appendingPathComponent("source")
        let destinationDirectory = fixture.appendingPathComponent("destination")
        try fm.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: false)
        let source = sourceDirectory.appendingPathComponent("item"), destination = destinationDirectory.appendingPathComponent("item")
        let original = Data("original fixture".utf8), external = Data("external fixture".utf8)
        try original.write(to: source)
        let sourceParent = try OperationParent(of: source), destinationParent = try OperationParent(of: destination)
        defer { close(sourceParent.descriptor); close(destinationParent.descriptor) }
        let control = OperationControl()
        let step = OperationMove(from: source.path, to: destination.path,
                                 signature: try await signature(source, control: control, contents: false),
                                 fromParent: sourceParent.identity, toParent: destinationParent.identity, metadataOnly: true)
        try sourceParent.validate(source)
        try destinationParent.validate(destination)
        // The destination appears only after validation: the syscall must refuse without clobbering it.
        try external.write(to: destination)
        var collisionRefused = false
        do { try sourceParent.rename(source, to: destination, parent: destinationParent) }
        catch let error as POSIXError { collisionRefused = error.code == .EEXIST }
        guard collisionRefused, try Data(contentsOf: source) == original, try Data(contentsOf: destination) == external else {
            throw OperationFailure.message("Operations self-check: exclusive rename overwrote a newly appeared destination")
        }
        try fm.removeItem(at: destination)
        let savedSource = fixture.appendingPathComponent("saved-source"), savedDestination = fixture.appendingPathComponent("saved-destination")
        let foreignSource = fixture.appendingPathComponent("foreign-source"), foreignDestination = fixture.appendingPathComponent("foreign-destination")
        try fm.createDirectory(at: foreignSource, withIntermediateDirectories: false)
        try fm.createDirectory(at: foreignDestination, withIntermediateDirectories: false)
        try external.write(to: foreignSource.appendingPathComponent("item"))
        try external.write(to: foreignDestination.appendingPathComponent("item"))
        journal.records.append(OperationRecord(id: UUID(), title: "Pinned-parent crash fixture", moves: [step], pending: 0))
        let record = journal.records.count - 1
        try persist()
        try sourceParent.validate(source)
        try destinationParent.validate(destination)
        // Replace both parents after the last check. Held descriptors still name the original directories.
        try fm.moveItem(at: sourceDirectory, to: savedSource)
        try fm.moveItem(at: destinationDirectory, to: savedDestination)
        try fm.createSymbolicLink(at: sourceDirectory, withDestinationURL: foreignSource)
        try fm.createSymbolicLink(at: destinationDirectory, withDestinationURL: foreignDestination)
        var sourceRefused = false, destinationRefused = false
        do { try sourceParent.validate(source) } catch { sourceRefused = true }
        do { try destinationParent.validate(destination) } catch { destinationRefused = true }
        try sourceParent.rename(source, to: destination, parent: destinationParent)
        var recoveryRefused = false
        do { try await reconcilePending(record, control: control) } catch { recoveryRefused = true }
        journal.records[record].state = "redoing"
        await historyFailed(record, previouslyApplied: 0, error: OperationFailure.message("Fixture parent replacement"))
        guard sourceRefused, destinationRefused, recoveryRefused, journal.records[record].pending == 0,
              journal.records[record].state == "redoing",
              try Data(contentsOf: source) == external, try Data(contentsOf: destination) == external,
              !exists(savedSource.appendingPathComponent("item")),
              try Data(contentsOf: savedDestination.appendingPathComponent("item")) == original else {
            throw OperationFailure.message("Operations self-check: parent replacement redirected a rename or erased pending recovery")
        }
        try fm.removeItem(at: sourceDirectory)
        try fm.removeItem(at: destinationDirectory)
        try fm.moveItem(at: savedSource, to: sourceDirectory)
        try fm.moveItem(at: savedDestination, to: destinationDirectory)
        // A known Trash result must be reconciled directly, not replaced by a stale bookmark target.
        journal.records[record].moves[0].trashBookmark = Data([1])
        try await reconcilePending(record, control: control)
        guard journal.records[record].pending == nil, journal.records[record].moves[0].applied else {
            throw OperationFailure.message("Operations self-check: restored parents and a known Trash result did not reconcile a completed rename")
        }
        try await rollback(record, finalState: "cancelled")
        guard try Data(contentsOf: source) == original, !exists(destination),
              try Data(contentsOf: foreignSource.appendingPathComponent("item")) == external,
              try Data(contentsOf: foreignDestination.appendingPathComponent("item")) == external else {
            throw OperationFailure.message("Operations self-check: pinned-parent recovery changed unrelated fixture data")
        }
    }
}
