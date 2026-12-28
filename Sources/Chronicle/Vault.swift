import Darwin
import Foundation

private struct StatInfo {
    var kind: String
    var mode: UInt32
    var mtimeNS: Int64
    var size: Int64
}

private final class ChunkAccum {
    var chunks: [String] = []
    var lengths: [Int] = []
    var newBytes: Int64 = 0
    var reusedBytes: Int64 = 0

    func reset() {
        chunks.removeAll(keepingCapacity: true)
        lengths.removeAll(keepingCapacity: true)
        newBytes = 0
        reusedBytes = 0
    }
}

/// `fsync` submits bytes to the drive. On macOS it can return while they still sit in the drive cache.
/// One `F_FULLFSYNC` flushes that whole cache, so it runs once, on the version file, just before the rename.
private enum Durable {
    static func sync(_ path: String) throws {
        let fd = open(path, O_RDONLY)
        if fd < 0 {
            throw ChronicleError.fail(String(cString: strerror(errno)))
        }
        let result = fsync(fd)
        let saved = errno
        close(fd)
        if result != 0 {
            throw ChronicleError.fail(String(cString: strerror(saved)))
        }
    }

    static func force(_ path: String) throws {
        let fd = open(path, O_RDONLY)
        if fd < 0 {
            throw ChronicleError.fail(String(cString: strerror(errno)))
        }
        let result = fcntl(fd, F_FULLFSYNC)
        let saved = errno
        close(fd)
        if result != 0 {
            throw ChronicleError.fail(String(cString: strerror(saved)))
        }
    }
}

/// Writes bytes and fsyncs them before the final name exists.
/// The directories that hold that name are fsynced later, before the version file is published.
private func installDurable(_ encoded: Data, at url: URL, noun: String, names: inout Set<String>) throws {
    let directory = url.deletingLastPathComponent()
    let partial = directory.appendingPathComponent(url.lastPathComponent + ".partial")
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoded.write(to: partial, options: .atomic)
        try Durable.sync(partial.path)
    } catch {
        try? FileManager.default.removeItem(at: partial)
        let detail = (error as? ChronicleError)?.message ?? error.localizedDescription
        throw ChronicleError.fail("Could not store \(noun) (\(detail)).")
    }
    var reason = ""
    let wrote = partial.path.withCString { source in
        url.path.withCString { dest in
            if rename(source, dest) == 0 { return true }
            reason = String(cString: strerror(errno))
            return false
        }
    }
    if !wrote {
        try? FileManager.default.removeItem(at: partial)
        throw ChronicleError.fail("Could not store \(noun) (\(reason)).")
    }
    names.insert(directory.path)
    let parent = directory.deletingLastPathComponent().path
    if parent != directory.path { names.insert(parent) }
}

/// Hashes created by one snapshot attempt. The names sit in a file so a large folder
/// does not keep every new chunk id in memory. A crash leaves the file; the next attempt
/// deletes it and does not treat those ids as chunks to remove.
private final class HashList {
    private let url: URL
    private var handle: FileHandle?
    private var buffer = Data()

    init(url: URL) {
        self.url = url
        try? FileManager.default.removeItem(at: url)
    }

    func append(_ hash: String) {
        buffer.append(contentsOf: hash.utf8)
        buffer.append(10)
        if buffer.count >= 64 * 1024 { flush() }
    }

    /// The hashes this attempt wrote, then the list is removed. The files stay until the caller decides.
    func recorded() -> [String] {
        flush()
        close()
        guard let reader = FileHandle(forReadingAtPath: url.path) else {
            try? FileManager.default.removeItem(at: url)
            return []
        }
        defer {
            try? reader.close()
            try? FileManager.default.removeItem(at: url)
        }
        var hashes: [String] = []
        var pending = Data()
        while true {
            let piece = (try? reader.read(upToCount: 64 * 1024)) ?? Data()
            if piece.isEmpty { break }
            pending.append(piece)
            while let newline = pending.firstIndex(of: 10) {
                let line = pending[..<newline]
                if !line.isEmpty {
                    hashes.append(String(decoding: line, as: UTF8.self))
                }
                pending.removeSubrange(..<pending.index(after: newline))
            }
        }
        return hashes
    }

    /// The attempt was published. Drop the list and leave the chunks.
    func forget() {
        flush()
        close()
        try? FileManager.default.removeItem(at: url)
    }

    private func flush() {
        guard !buffer.isEmpty else { return }
        if handle == nil {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = try? FileHandle(forWritingTo: url)
        }
        try? handle?.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    private func close() {
        try? handle?.close()
        handle = nil
    }
}

/// True when the path is a regular file larger than a stored chunk or directory record can be.
private func regularFileIsLargerThan(_ url: URL, _ limit: Int) -> Bool {
    let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard values?.isRegularFile == true, let size = values?.fileSize else { return false }
    return size > limit
}

private final class ChunkStore {
    let root: URL
    private var pendingNames = Set<String>()
    private let createdList: HashList

    init(root: URL) {
        self.root = root
        createdList = HashList(url: root.appendingPathComponent(".new-chunks"))
    }

    func put(_ data: Data) throws -> (hash: String, isNew: Bool) {
        let hash = Digest.sha256(data)
        let url = chunkURL(hash)
        // The bytes were just hashed. Reading the stored file back, to decompress
        // and hash it again, doubles a re-read. Verify History is that check.
        // A missing file is written. A file that is already there is reused as it is.
        // The id is not remembered: a large folder would keep millions of them.
        if FileManager.default.fileExists(atPath: url.path) {
            return (hash, false)
        }
        try store(ChunkCodec.encode(data), at: url, hash: hash, track: true)
        return (hash, true)
    }

    func flushNames() throws {
        for path in pendingNames.sorted() {
            do {
                try Durable.sync(path)
            } catch {
                let detail = (error as? ChronicleError)?.message ?? error.localizedDescription
                throw ChronicleError.fail("Could not make the history durable (\(detail)).")
            }
        }
        pendingNames.removeAll()
    }

    /// Moves a damaged chunk aside so the next re-read sees it as missing and writes a good copy.
    /// An older `.damaged` file is removed first. `rename` will not replace it, and the bad chunk would stay in use.
    func quarantine(_ hash: String) {
        let url = chunkURL(hash)
        let damaged = url.deletingLastPathComponent().appendingPathComponent(hash + ".damaged")
        if FileManager.default.fileExists(atPath: damaged.path) {
            unlink(damaged.path)
        }
        _ = url.path.withCString { source in
            damaged.path.withCString { dest in
                rename(source, dest)
            }
        }
    }

    private func store(_ encoded: Data, at url: URL, hash: String, track: Bool) throws {
        try installDurable(encoded, at: url, noun: "a chunk", names: &pendingNames)
        if track { createdList.append(hash) }
    }

    /// `unread` is a failed read. The file stays. `damaged` means the bytes were read
    /// and the hash did not match, or the chunk would not decompress.
    func check(_ hash: String) -> String {
        let url = chunkURL(hash)
        if !FileManager.default.fileExists(atPath: url.path) { return "missing" }
        // A file this large cannot be a valid chunk. Reading it would fill memory.
        if regularFileIsLargerThan(url, ChunkCodec.maxFileBytes) { return "damaged" }
        let raw: Data
        do {
            raw = try Data(contentsOf: url)
        } catch {
            return "unread"
        }
        do {
            let data = try ChunkCodec.decode(raw)
            if Digest.sha256(data) != hash { return "damaged" }
            return "ok"
        } catch {
            return "damaged"
        }
    }

    func read(_ hash: String) throws -> Data {
        guard Digest.isHash(hash) else { throw ChronicleError.fail("A chunk id is not a SHA-256.") }
        let url = chunkURL(hash)
        if regularFileIsLargerThan(url, ChunkCodec.maxFileBytes) {
            throw ChronicleError.fail("A chunk is larger than Chronicle allows.")
        }
        let raw = try Data(contentsOf: url)
        let data = try ChunkCodec.decode(raw)
        if Digest.sha256(data) != hash {
            throw ChronicleError.fail("Damaged chunk \(hash.prefix(12)).")
        }
        return data
    }

    func discardNew() {
        let hashes = createdList.recorded()
        guard !hashes.isEmpty else { return }
        // A missing file was just written again. An older version may already name it.
        // Delete it only when every version was read and none of them name it.
        guard let live = try? Vault.referencedNames(root), live.complete else { return }
        for hash in hashes where !live.chunks.contains(hash) {
            try? FileManager.default.removeItem(at: root.appendingPathComponent("chunks").appendingPathComponent(String(hash.prefix(2))).appendingPathComponent(hash))
        }
    }

    func keepNew() {
        createdList.forget()
    }

    private func chunkURL(_ hash: String) -> URL {
        let shard = String(hash.prefix(2))
        return root.appendingPathComponent("chunks").appendingPathComponent(shard).appendingPathComponent(hash)
    }
}

/// A directory listing, named by the SHA-256 of its canonical JSON and stored like a chunk.
private final class TreeStore {
    let root: URL
    private var pendingNames = Set<String>()
    private let createdList: HashList
    /// A directory of 10,000 names is about 2 MB of JSON. Leave room above the chunk cap.
    static let maxBytes = 32 * 1024 * 1024

    init(root: URL) {
        self.root = root
        createdList = HashList(url: root.appendingPathComponent(".new-trees"))
    }

    func put(_ data: Data) throws -> (hash: String, isNew: Bool) {
        // A record read() cannot decode must not be published. The version stays unwritten.
        let limit = min(Vault.directoryRecordLimit ?? Self.maxBytes, Self.maxBytes)
        if data.count > limit {
            throw ChronicleError.fail("A directory record is larger than Chronicle allows.")
        }
        let hash = Digest.sha256(data)
        let url = Self.fileURL(root, hash)
        let exists = FileManager.default.fileExists(atPath: url.path)
        if exists && check(hash) == "ok" {
            return (hash, false)
        }
        try store(ChunkCodec.encode(data), at: url, hash: hash, track: !exists)
        return (hash, !exists)
    }

    func check(_ hash: String) -> String {
        Self.status(root, hash)
    }

    func read(_ hash: String) throws -> Data {
        try Self.load(root, hash)
    }

    /// Reads one directory record. Does not open the rollback list.
    static func load(_ root: URL, _ hash: String) throws -> Data {
        guard Digest.isHash(hash) else { throw ChronicleError.fail("A directory id is not a SHA-256.") }
        let url = fileURL(root, hash)
        if regularFileIsLargerThan(url, 16 + TreeStore.maxBytes) {
            throw ChronicleError.fail("A directory record is larger than Chronicle allows.")
        }
        let raw = try Data(contentsOf: url)
        let data = try ChunkCodec.decode(raw, max: maxBytes)
        if Digest.sha256(data) != hash {
            throw ChronicleError.fail("Damaged directory record \(hash.prefix(12)).")
        }
        return data
    }

    static func status(_ root: URL, _ hash: String) -> String {
        let url = fileURL(root, hash)
        if !FileManager.default.fileExists(atPath: url.path) { return "missing" }
        if regularFileIsLargerThan(url, 16 + TreeStore.maxBytes) { return "damaged" }
        do {
            _ = try load(root, hash)
            return "ok"
        } catch {
            return "damaged"
        }
    }

    func discardNew() {
        let hashes = createdList.recorded()
        guard !hashes.isEmpty else { return }
        guard let live = try? Vault.referencedNames(root), live.complete else { return }
        for hash in hashes where !live.trees.contains(hash) {
            try? FileManager.default.removeItem(at: root.appendingPathComponent("trees").appendingPathComponent(String(hash.prefix(2))).appendingPathComponent(hash))
        }
    }

    func keepNew() {
        createdList.forget()
    }

    func flushNames() throws {
        for path in pendingNames.sorted() {
            do {
                try Durable.sync(path)
            } catch {
                let detail = (error as? ChronicleError)?.message ?? error.localizedDescription
                throw ChronicleError.fail("Could not make the history durable (\(detail)).")
            }
        }
        pendingNames.removeAll()
    }

    private func store(_ encoded: Data, at url: URL, hash: String, track: Bool) throws {
        try installDurable(encoded, at: url, noun: "a directory", names: &pendingNames)
        if track { createdList.append(hash) }
    }

    private static func fileURL(_ root: URL, _ hash: String) -> URL {
        let shard = String(hash.prefix(2))
        return root.appendingPathComponent("trees").appendingPathComponent(shard).appendingPathComponent(hash)
    }
}

private final class VaultLock {
    private var fd: Int32

    init(url: URL) throws {
        let fd = url.path.withCString { open($0, O_CREAT | O_RDWR, 0o644) }
        if fd < 0 {
            throw ChronicleError.fail("Could not lock the history (\(String(cString: strerror(errno)))).")
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            throw ChronicleError.fail("Another snapshot is using this history.")
        }
        self.fd = fd
    }

    func release() {
        if fd >= 0 {
            flock(fd, LOCK_UN)
            close(fd)
            fd = -1
        }
    }

    deinit { release() }
}

enum Vault {
    /// Self-test only. The next snapshot throws once at this point.
    enum SnapshotFault {
        /// Throws after the manifest has been written to a temporary file, before it is published.
        case publishingManifest
        case writingHead
        /// Throws after the first file of a move has been copied, before the original is removed.
        case copyingHistory
        /// Removes one copied version before the check, so the copy can look intact and still disagree.
        case droppingCopiedVersion
    }

    static var fault: SnapshotFault?
    /// Self-test only. A directory record larger than this many bytes is refused. Nil uses the format limit.
    static var directoryRecordLimit: Int?
    /// Self-test only. When set, `snapshot` fills `files` after the version is published.
    /// Production leaves that list empty so a large folder is not expanded back into memory.
    static var retainFilesForTest = false

    /// A launch scan. `changed` means a watch snapshot would keep a version.
    /// `settled` is false when a version was published while the folder was being read.
    struct Probe: Equatable {
        var changed: Bool
        var settled: Bool
    }

    static func snapshot(
        source: URL,
        vault: URL,
        label: String,
        reason: String,
        verify: Bool,
        thin: Bool = true,
        progress: ((String) -> Void)? = nil,
        isCancelled: (() -> Bool)? = nil
    ) throws -> Snapshot? {
        if !SnapshotPlace.isReachable(vault.path) {
            throw ChronicleError.fail("Snapshots are unavailable. Plug the drive back in.")
        }
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let lock = try VaultLock(url: vault.appendingPathComponent("lock"))
        defer { lock.release() }
        _ = try healUnlocked(vault)

        let sourceURL = URL(fileURLWithPath: source.resolvingSymlinksInPath().path, isDirectory: true)
        guard isDirectory(sourceURL.path) else {
            throw ChronicleError.fail("Choose a folder to watch.")
        }
        let config = try ensureConfig(vault: vault, source: sourceURL, name: sourceURL.lastPathComponent)
        try config.chunk.validate()

        let pending = vault.appendingPathComponent("pending")
        // Heal removes this marker only after a complete cleanup. A snapshot must not
        // clear it again, or the next open will not retry that cleanup.
        let keepPending = FileManager.default.fileExists(atPath: pending.path)
        try Data("1".utf8).write(to: pending, options: .atomic)
        let store = ChunkStore(root: vault)
        let trees = TreeStore(root: vault)
        var committed = false
        defer {
            invalidateTotals(vault.path)
            if !committed {
                store.discardNew()
                trees.discardNew()
            }
            if !keepPending {
                try? FileManager.default.removeItem(at: pending)
            }
            fault = nil
            directoryRecordLimit = nil
        }

        let parent = try newestParent(vault)
        try stopIfCancelled(isCancelled)
        let built = try FolderWalker.scan(
            source: sourceURL,
            vault: vault,
            skip: Set(config.skipNames),
            parent: parent,
            verify: verify,
            store: store,
            trees: trees,
            params: config.chunk,
            progress: progress,
            isCancelled: isCancelled
        )

        try stopIfCancelled(isCancelled)
        let previous = try accessSets(parent, vault: vault, skip: Set(config.skipNames))
        guard Snapshot.shouldKeep(
            reason: reason,
            stats: built.stats,
            carried: built.carried,
            unread: built.unread,
            parentCarried: previous.carried,
            parentUnread: previous.unread
        ) else { return nil }

        try stopIfCancelled(isCancelled)
        var snap = Snapshot(
            format: AppInfo.format,
            id: SnapshotID.make(),
            parent: parent.id,
            created: TimeText.nowISO(),
            label: label,
            reason: reason,
            source: sourceURL.path,
            files: [],
            skipped: built.skipped,
            stats: built.stats,
            tree: built.rootTree
        )
        let directory = vault.appendingPathComponent("snapshots")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Each new file is fsynced, then the directories that name it. One F_FULLFSYNC
        // of the version file flushes the drive cache. The rename after that is the commit.
        // The head is an index listHeads can rebuild.
        try store.flushNames()
        try trees.flushNames()
        try publishBody(snap, directory: directory)
        committed = true
        // The version names these chunks. Drop the rollback list without deleting them.
        store.keepNew()
        trees.keepNew()
        try syncDurable(directory)
        do {
            try checkFault(.writingHead)
            try JSONFile.write(snap.head, to: directory.appendingPathComponent(snap.id + ".head.json"), pretty: true)
        } catch {
            // The body is the version. listHeads rebuilds a missing head.
        }
        // Record the resolved source. Skip list, chunk size, name, and created are read again
        // so this write cannot put back a list the user changed while the folder was being read.
        var updated = config
        updated.source = sourceURL.path
        let configURL = vault.appendingPathComponent("vault.json")
        if let fresh = try? JSONFile.read(VaultConfig.self, from: configURL),
           fresh.id == config.id,
           fresh.format == config.format {
            updated.skipNames = fresh.skipNames
            updated.chunk = fresh.chunk
            updated.name = fresh.name
            updated.created = fresh.created
        }
        try? JSONFile.write(updated, to: configURL, pretty: true)
        // Put Back skips this. Thinning can delete the version about to be copied,
        // and the copy then fails with that chunk gone. The next snapshot still thins.
        if thin {
            let thinned = (try? pruneUnlocked(vault, now: Date())) ?? .none
            snap.pruned = thinned.count
            snap.pruneDetail = thinned
        }
        if retainFilesForTest, let tree = snap.tree {
            snap.files = try expandTree(vault, tree)
        }
        return snap
    }

    static func probe(source: URL, vault: URL) throws -> Probe {
        let sourceURL = URL(fileURLWithPath: source.resolvingSymlinksInPath().path, isDirectory: true)
        guard isDirectory(sourceURL.path) else {
            throw ChronicleError.fail("Choose a folder to watch.")
        }
        let baseline = try? listHeads(vault).first?.id
        let parent = try newestParent(vault)
        let skip = Set((try? config(vault).skipNames) ?? VaultConfig.defaultSkip)
        let built = try FolderWalker.scan(
            source: sourceURL,
            vault: vault,
            skip: skip,
            parent: parent,
            verify: false,
            store: nil,
            trees: nil,
            params: .standard,
            progress: nil,
            isCancelled: nil
        )
        let after = try? listHeads(vault).first?.id
        if after != baseline {
            return Probe(changed: false, settled: false)
        }
        let previous = try accessSets(parent, vault: vault, skip: skip)
        return Probe(
            changed: Snapshot.shouldKeep(
                reason: "watch",
                stats: built.stats,
                carried: built.carried,
                unread: built.unread,
                parentCarried: previous.carried,
                parentUnread: previous.unread
            ),
            settled: true
        )
    }

    /// How many version headers `listHeads` has opened. A healthy header counts once per call.
    private static var headFileReads = 0

    static func headFileReadCount() -> Int { headFileReads }

    /// Directory records read by the last pass that named live chunks. A shared record counts once.
    private static var gcDirectoryReads = 0

    static func gcDirectoryReadCount() -> Int { gcDirectoryReads }

    static func listHeads(_ vault: URL) throws -> [SnapshotHead] {
        let directory = vault.appendingPathComponent("snapshots")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var heads: [SnapshotHead] = []
        var got = Set<String>()
        let seen = Set(names)
        for name in names where name.hasSuffix(".json") && !name.hasSuffix(".head.json") {
            let id = String(name.dropLast(".json".count))
            guard SnapshotID.valid(id) else { continue }
            let headURL = directory.appendingPathComponent(id + ".head.json")
            if seen.contains(headURL.lastPathComponent),
               let head = readHeadFile(headURL),
               head.id == id {
                heads.append(head)
                got.insert(id)
                continue
            }
            // A missing or unreadable index is rebuilt from the version file.
            // The directory records are not read. Opening the version does that.
            if let stored = try? readStored(vault, id) {
                let head = stored.snapshot().head
                try? JSONFile.write(head, to: headURL, pretty: true)
                heads.append(head)
                got.insert(id)
            }
        }
        for name in names where name.hasSuffix(".head.json") && !name.contains(".partial") {
            let id = String(name.dropLast(".head.json".count))
            // The pass above already kept this header. Do not open it again.
            if got.contains(id) { continue }
            let url = directory.appendingPathComponent(name)
            guard let head = readHeadFile(url), SnapshotID.valid(head.id) else { continue }
            // A head is an index. The version file is the version.
            guard seen.contains(head.id + ".json"), got.insert(head.id).inserted else { continue }
            heads.append(head)
        }
        heads.sort { lhs, rhs in
            if lhs.created == rhs.created { return lhs.id > rhs.id }
            return lhs.created > rhs.created
        }
        var unique: [SnapshotHead] = []
        var ids = Set<String>()
        for head in heads where ids.insert(head.id).inserted {
            unique.append(head)
        }
        return unique
    }

    private static func readHeadFile(_ url: URL) -> SnapshotHead? {
        headFileReads += 1
        return try? JSONFile.read(SnapshotHead.self, from: url)
    }

    static func latestDate(_ vault: URL) -> Date? {
        guard let iso = try? listHeads(vault).first?.created else { return nil }
        return TimeText.parse(iso)
    }

    /// Logical size of the newest version, from that one head file.
    /// Snapshot ids sort by time, so the greatest name is the newest. This does not list the history.
    static func latestLogicalBytes(_ vault: URL) -> Int64? {
        let directory = vault.appendingPathComponent("snapshots")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return nil
        }
        let heads = names.compactMap { name -> String? in
            guard name.hasSuffix(".head.json"), !name.contains(".partial") else { return nil }
            let id = String(name.dropLast(".head.json".count))
            guard SnapshotID.valid(id) else { return nil }
            return name
        }
        guard let newest = heads.max() else { return nil }
        return readHeadFile(directory.appendingPathComponent(newest))?.stats.logicalBytes
    }

    static func load(_ vault: URL, _ id: String) throws -> Snapshot {
        guard SnapshotID.valid(id) else { throw ChronicleError.fail("Unknown version.") }
        let url = vault.appendingPathComponent("snapshots").appendingPathComponent(id + ".json")
        if !FileManager.default.fileExists(atPath: url.path) {
            throw ChronicleError.fail("That version is already gone.")
        }
        let stored = try JSONFile.read(StoredSnapshot.self, from: url)
        if stored.format != AppInfo.format || stored.id != id {
            throw ChronicleError.fail("Version \(id) does not belong to this history.")
        }
        var snap = stored.snapshot()
        // A rewritten body can carry its own file list. That list wins.
        // A published body names one directory record and leaves the list out.
        if snap.files.isEmpty, let tree = stored.tree, !tree.isEmpty {
            snap.files = try expandTree(vault, tree)
        }
        return snap
    }

    /// The version a comparison uses. The recorded parent wins when it still loads.
    /// Otherwise the newest version that still exists before this one. The first version
    /// compares with nothing. The comparison waits only when no earlier version loads.
    struct Comparison {
        var parent: Snapshot?
        var comparable: Bool
        var substituted: Bool
    }

    static func compared(vault: URL, to snap: Snapshot) -> Comparison {
        if snap.parent == nil {
            return Comparison(parent: nil, comparable: true, substituted: false)
        }
        if let parentID = snap.parent, let parent = try? load(vault, parentID) {
            return Comparison(parent: parent, comparable: true, substituted: false)
        }
        let older = ((try? snapshotIDs(vault)) ?? []).filter { $0 < snap.id }.sorted()
        for id in older.reversed() {
            if let parent = try? load(vault, id) {
                return Comparison(parent: parent, comparable: true, substituted: true)
            }
        }
        return Comparison(parent: nil, comparable: false, substituted: false)
    }

    /// New bytes for one version row. A parent file that is still there keeps the saved counts.
    /// A missing parent file is measured against the predecessor the comparison uses.
    static func glance(vault: URL, snap: Snapshot) -> VersionGlance {
        if let parent = snap.parent, !parentBodyExists(vault, parent) {
            let basis = compared(vault: vault, to: snap)
            return Diff.measure(snap: snap, parent: basis.parent, substituted: basis.substituted)
        }
        return storedGlance(snap.stats)
    }

    private static let rowCacheLock = NSLock()
    private static var rowCache: [String: VersionGlance] = [:]

    /// Rows remembered for one history. A version that has left the list is not among them.
    static func rowCacheCount(vault: URL) -> Int {
        let prefix = vault.path + "\n"
        rowCacheLock.lock()
        let count = rowCache.keys.filter { $0.hasPrefix(prefix) }.count
        rowCacheLock.unlock()
        return count
    }

    /// Forgets every remembered row for this history. Removing the folder, or moving it, calls this.
    static func discardRowGlances(_ vault: URL) {
        let prefix = vault.path + "\n"
        rowCacheLock.lock()
        rowCache = rowCache.filter { !$0.key.hasPrefix(prefix) }
        rowCacheLock.unlock()
    }

    /// The version list. Rows whose parent file is present use the head. A missing parent
    /// is measured once and kept while that version is still listed. A version that has
    /// left the list drops its row. A parent file that is back uses the head again.
    static func rowGlances(vault: URL, heads: [SnapshotHead]) -> [String: VersionGlance] {
        let directory = vault.appendingPathComponent("snapshots")
        let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        let present = names.map(Set.init)
        let prefix = vault.path + "\n"
        rowCacheLock.lock()
        if present != nil {
            let live = Set(heads.map(\.id))
            for key in rowCache.keys where key.hasPrefix(prefix) {
                let id = String(key.dropFirst(prefix.count))
                if !live.contains(id) { rowCache.removeValue(forKey: key) }
            }
        }
        rowCacheLock.unlock()
        var shown: [String: VersionGlance] = [:]
        shown.reserveCapacity(heads.count)
        for head in heads {
            let key = prefix + head.id
            let parentMissing = present.map { listed in
                head.parent.map { !listed.contains($0 + ".json") } ?? false
            } ?? false
            // A list that cannot be read uses the head and leaves a saved measurement in place.
            if present == nil {
                shown[head.id] = storedGlance(head.stats)
                continue
            }
            rowCacheLock.lock()
            let cached = parentMissing ? rowCache[key] : nil
            if !parentMissing { rowCache.removeValue(forKey: key) }
            rowCacheLock.unlock()
            if let cached {
                shown[head.id] = cached
                continue
            }
            if parentMissing, let snap = try? load(vault, head.id) {
                let glance = self.glance(vault: vault, snap: snap)
                rowCacheLock.lock()
                rowCache[key] = glance
                rowCacheLock.unlock()
                shown[head.id] = glance
            } else {
                shown[head.id] = storedGlance(head.stats)
            }
        }
        return shown
    }

    private static func parentBodyExists(_ vault: URL, _ parent: String) -> Bool {
        let url = vault.appendingPathComponent("snapshots").appendingPathComponent(parent + ".json")
        return FileManager.default.fileExists(atPath: url.path)
    }

    private static func storedGlance(_ stats: SnapshotStats) -> VersionGlance {
        let quiet = stats.newChunkBytes == 0 && stats.addedFiles == 0 && stats.changedFiles == 0 && stats.removedFiles == 0
        return VersionGlance(newBytes: stats.newChunkBytes, quiet: quiet)
    }

    /// Version rows from the counts already stored on each head. No directory record is read.
    static func storedGlances(_ heads: [SnapshotHead]) -> [String: VersionGlance] {
        var shown: [String: VersionGlance] = [:]
        shown.reserveCapacity(heads.count)
        for head in heads {
            shown[head.id] = storedGlance(head.stats)
        }
        return shown
    }

    /// A snapshot or folder is on screen. Walks of every chunk and directory record wait.
    /// The thread that is reading the folder does not wait on itself.
    private static let folderReadLock = NSLock()
    private static let folderReadKey = "com.tim.chronicle.folderRead"
    private static var folderReads = 0
    private static var folderReadPauses = 0

    static func beginFolderRead() {
        let depth = (Thread.current.threadDictionary[folderReadKey] as? Int) ?? 0
        Thread.current.threadDictionary[folderReadKey] = depth + 1
        folderReadLock.lock()
        folderReads += 1
        folderReadLock.unlock()
    }

    static func endFolderRead() {
        let depth = (Thread.current.threadDictionary[folderReadKey] as? Int) ?? 0
        if depth > 1 {
            Thread.current.threadDictionary[folderReadKey] = depth - 1
        } else {
            Thread.current.threadDictionary.removeObject(forKey: folderReadKey)
        }
        folderReadLock.lock()
        if folderReads > 0 { folderReads -= 1 }
        folderReadLock.unlock()
    }

    static func folderReadPauseCount() -> Int {
        folderReadLock.lock()
        let value = folderReadPauses
        folderReadLock.unlock()
        return value
    }

    /// Stops a database walk while another thread is reading a snapshot or folder.
    private static func pauseForFolderRead() {
        while true {
            let mine = ((Thread.current.threadDictionary[folderReadKey] as? Int) ?? 0) > 0
            folderReadLock.lock()
            let busy = folderReads > 0 && !mine
            if busy { folderReadPauses += 1 }
            folderReadLock.unlock()
            if !busy { return }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    static func totals(_ vault: URL) throws -> VaultTotals {
        var latest: VaultTotals?
        // A snapshot during the walk changes the generation. Count again, a few times,
        // and keep the figure only when nothing changed underneath it.
        for _ in 0..<3 {
            totalsLock.lock()
            let generation = totalsGeneration[vault.path] ?? 0
            if let cached = totalsCache[vault.path], cached.generation == generation {
                totalsLock.unlock()
                return cached.totals
            }
            totalsLock.unlock()
            let measured = try measureTotals(vault)
            latest = measured
            totalsLock.lock()
            if (totalsGeneration[vault.path] ?? 0) == generation {
                totalsCache[vault.path] = (generation, measured)
                totalsLock.unlock()
                return measured
            }
            totalsLock.unlock()
        }
        return latest ?? VaultTotals(
            snapshotCount: 0,
            storedBytes: 0,
            chunkBytes: 0,
            manifestBytes: 0,
            rawCopyBytes: 0,
            latestLogicalBytes: 0
        )
    }

    /// The next totals read walks the vault again. A snapshot, delete, or cleanup calls this.
    static func invalidateTotals(_ path: String) {
        totalsLock.lock()
        totalsGeneration[path, default: 0] += 1
        totalsLock.unlock()
    }

    private static let totalsLock = NSLock()
    private static var totalsCache: [String: (generation: Int, totals: VaultTotals)] = [:]
    private static var totalsGeneration: [String: Int] = [:]

    private static func measureTotals(_ vault: URL) throws -> VaultTotals {
        let heads = try listHeads(vault)
        let chunkBytes = directoryBytes(vault.appendingPathComponent("chunks"))
        var manifestBytes = directoryBytes(vault.appendingPathComponent("snapshots"))
        manifestBytes += directoryBytes(vault.appendingPathComponent("trees"))
        for name in ["vault.json", "FORMAT"] {
            manifestBytes += fileBytes(vault.appendingPathComponent(name))
        }
        let raw = heads.reduce(Int64(0)) { $0 + $1.stats.logicalBytes }
        return VaultTotals(
            snapshotCount: heads.count,
            storedBytes: chunkBytes + manifestBytes,
            chunkBytes: chunkBytes,
            manifestBytes: manifestBytes,
            rawCopyBytes: raw,
            latestLogicalBytes: heads.first?.stats.logicalBytes ?? 0
        )
    }

    static func config(_ vault: URL) throws -> VaultConfig {
        try JSONFile.read(VaultConfig.self, from: vault.appendingPathComponent("vault.json"))
    }

    /// A history that is already on disk. Nothing is created or rewritten.
    static func existingHistory(_ vault: URL) throws -> VaultConfig {
        if !SnapshotPlace.isReachable(vault.path) {
            throw ChronicleError.fail("Snapshots are unavailable. Plug the drive back in.")
        }
        let root = vault.standardizedFileURL
        let configURL = root.appendingPathComponent("vault.json")
        guard FileManager.default.fileExists(atPath: configURL.path),
              FileManager.default.fileExists(atPath: root.appendingPathComponent("FORMAT").path) else {
            throw ChronicleError.fail("That folder is not a Chronicle history.")
        }
        let config = try JSONFile.read(VaultConfig.self, from: configURL)
        guard config.format == AppInfo.format else {
            throw ChronicleError.fail("This history is \(config.format). Chronicle reads \(AppInfo.format).")
        }
        return config
    }

    /// Rewrites only `skipNames` on a history that is already on disk.
    /// Chunk size, source, id, name, and created stay as they are. Nothing is snapshotted.
    @discardableResult
    static func setSkipNames(vault: URL, skipNames: [String]) throws -> VaultConfig {
        if !SnapshotPlace.isReachable(vault.path) {
            throw ChronicleError.fail("Snapshots are unavailable. Plug the drive back in.")
        }
        let root = vault.standardizedFileURL
        let configURL = root.appendingPathComponent("vault.json")
        guard FileManager.default.fileExists(atPath: configURL.path),
              FileManager.default.fileExists(atPath: root.appendingPathComponent("FORMAT").path) else {
            throw ChronicleError.fail("That folder is not a Chronicle history.")
        }
        let names = FolderSetup.sanitize(skipNames)
        // The same lock a snapshot holds. Another process is refused while that lock is held.
        // The snapshot reads this file again before it records the source, so a list written
        // here is the one that stays.
        let lock = try VaultLock(url: root.appendingPathComponent("lock"))
        defer { lock.release() }
        var config = try JSONFile.read(VaultConfig.self, from: configURL)
        guard config.format == AppInfo.format else {
            throw ChronicleError.fail("This history is \(config.format). Chronicle reads \(AppInfo.format).")
        }
        config.skipNames = names
        try JSONFile.write(config, to: configURL, pretty: true)
        return config
    }

    static func restore(vault: URL, snapshot id: String, dest: URL, allowInsideSource: Bool) throws {
        let snap = try load(vault, id)
        let destination = dest.standardizedFileURL
        try guardDestination(destination, source: snap.source, vault: vault, allowInsideSource: allowInsideSource)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let store = ChunkStore(root: vault)
        let directories = snap.files.filter { $0.kind == "dir" }.sorted { $0.path.count > $1.path.count }
        for entry in snap.files where entry.kind == "file" || entry.kind == "link" {
            let url = try destinationURL(destination, entry.path)
            try prepareDirectory(url.deletingLastPathComponent(), root: destination)
            if entry.kind == "link" {
                try writeLink(url, target: entry.target ?? "", name: entry.path)
            } else {
                try writeFile(url, entry: entry, store: store)
            }
            if entry.mtimeNS != 0 {
                applyMtime(url.path, entry.mtimeNS)
            }
        }
        for entry in directories {
            let url = try destinationURL(destination, entry.path)
            try prepareDirectory(url, root: destination)
            chmod(url.path, mode_t(entry.mode))
            if entry.mtimeNS != 0 { applyMtime(url.path, entry.mtimeNS) }
        }
    }

    /// Read only the ancestors of this file in a tree-backed version.
    static func previewFile(vault: URL, snapshot id: String, path: String, copy: PreviewCopy) throws -> URL {
        let progress = copy.progress
        var complete = false
        defer { if !complete { copy.discard() } }
        guard !progress.isCancelled else { throw CancellationError() }
        guard RelPath.isSafe(path) else { throw ChronicleError.fail("Invalid preview path.") }
        let stored = try readStored(vault, id)
        let name = leafName(path)
        let missing = ChronicleError.fail("This version has no regular file at that path.")
        let entry: Entry
        if let files = stored.files, !files.isEmpty {
            guard let file = files.first(where: { $0.path == path }), file.kind == "file" else { throw missing }
            entry = file
        } else {
            guard let root = stored.tree,
                  let parent = try directoryHash(vault, root: root, path: parentPath(path)),
                  let node = try readNodes(vault, parent).first(where: { $0.name == name }),
                  node.kind == "file", let size = node.size, let chunks = node.chunks,
                  let lengths = node.lengths else { throw missing }
            entry = Entry(path: path, kind: "file", mode: 0, mtimeNS: 0, size: size,
                          chunks: chunks, lengths: lengths, target: nil)
        }
        guard !progress.isCancelled else { throw CancellationError() }
        let url = copy.directory.appendingPathComponent(name, isDirectory: false)
        let root = copy.directory.standardizedFileURL.path
        guard url.standardizedFileURL.path.hasPrefix(root + "/") else {
            throw ChronicleError.fail("Invalid preview path.")
        }
        guard FileManager.default.createFile(atPath: url.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw ChronicleError.fail("Could not create a temporary preview.")
        }
        let handle = try FileHandle(forWritingTo: url)
        let cap = PreviewLimit.cap(size: entry.size, name: name)
        do {
            if let cap, let note = PreviewLimit.note(cap: cap).data(using: .utf8) {
                try handle.write(contentsOf: note)
            }
            try streamFile(entry, store: ChunkStore(root: vault), to: handle, progress: progress, maxBytes: cap)
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        guard !progress.isCancelled else { throw CancellationError() }
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: url.path)
        complete = true
        return url
    }

    static func restoreFile(vault: URL, snapshot id: String, path: String, dest: URL, allowInsideSource: Bool) throws {
        let snap = try load(vault, id)
        guard let entry = snap.files.first(where: { $0.path == path }) else {
            throw ChronicleError.fail("That file is not in this version.")
        }
        if entry.kind == "dir" {
            throw ChronicleError.fail("Choose a file to restore.")
        }
        let destination = dest.standardizedFileURL
        try guardDestination(destination, source: snap.source, vault: vault, allowInsideSource: allowInsideSource)
        try refuseFolder(at: destination)
        try prepareDirectory(destination.deletingLastPathComponent(), root: destination.deletingLastPathComponent())
        let store = ChunkStore(root: vault)
        if entry.kind == "link" {
            try writeLink(destination, target: entry.target ?? "", name: entry.path)
        } else {
            try writeFile(destination, entry: entry, store: store)
        }
        if entry.mtimeNS != 0 { applyMtime(destination.path, entry.mtimeNS) }
    }

    /// Writes one file back to its path in the watched folder.
    /// The current folder is stored first, labeled, and only when it changed.
    /// The saved copy is finished before the file there is replaced. A folder is not put back here.
    @discardableResult
    static func putBack(vault: URL, snapshot id: String, path: String, source: URL) throws -> URL {
        guard RelPath.isSafe(path) else {
            throw ChronicleError.fail("Refusing a path that leaves the folder.")
        }
        let snap = try load(vault, id)
        guard let entry = snap.files.first(where: { $0.path == path }) else {
            throw ChronicleError.fail("That file is not in this version.")
        }
        if entry.kind != "file" && entry.kind != "link" {
            throw ChronicleError.fail("Choose a file to restore.")
        }
        let root = source.standardizedFileURL
        guard FileManager.default.fileExists(atPath: root.path) else {
            throw ChronicleError.fail("The folder is missing.")
        }
        let destination = try destinationURL(root, path)
        let destPath = PathGuard.canonicalLeaf(destination.path)
        let sourcePath = PathGuard.canonical(root.path)
        let vaultPath = PathGuard.canonical(vault.path)
        guard PathGuard.isInside(destPath, of: sourcePath) else {
            throw ChronicleError.fail("Refusing a path that leaves the folder.")
        }
        if PathGuard.isInside(destPath, of: vaultPath) {
            throw ChronicleError.fail("Choose a destination outside the history.")
        }
        try preparePutBackParents(destination.deletingLastPathComponent(), root: root)
        if lstatInfo(destination.path)?.kind == "dir" {
            throw ChronicleError.fail("A folder is where that file should be.")
        }
        // An automatic reason saves nothing when the folder matches the latest version.
        // The label keeps the version when something did change. A failure here leaves the file.
        // Thinning is skipped so this snapshot cannot delete the version being copied.
        let name = (path as NSString).lastPathComponent
        _ = try snapshot(
            source: root,
            vault: vault,
            label: "Before putting back \(name)",
            reason: "watch",
            verify: false,
            thin: false
        )
        let store = ChunkStore(root: vault)
        if entry.kind == "link" {
            try writeLink(destination, target: entry.target ?? "", name: entry.path)
        } else {
            try writeFile(destination, entry: entry, store: store)
        }
        if entry.mtimeNS != 0 { applyMtime(destination.path, entry.mtimeNS) }
        return destination
    }

    /// Writes one recorded folder and everything stored inside it. `dest` is that folder.
    /// Files already in `dest` stay until their own copy is complete. Other files there are left in place.
    static func restoreDirectory(vault: URL, snapshot id: String, path: String, dest: URL, allowInsideSource: Bool) throws {
        guard RelPath.isSafe(path) else {
            throw ChronicleError.fail("Refusing a path that leaves the folder.")
        }
        let snap = try load(vault, id)
        if let entry = snap.files.first(where: { $0.path == path }), entry.kind != "dir" {
            throw ChronicleError.fail("Choose a folder to restore.")
        }
        let inside = snap.files.filter { $0.path == path || $0.path.hasPrefix(path + "/") }
        guard inside.contains(where: { $0.path == path && $0.kind == "dir" }) else {
            throw ChronicleError.fail("That folder is not in this version.")
        }
        let destination = dest.standardizedFileURL
        try guardDestination(destination, source: snap.source, vault: vault, allowInsideSource: allowInsideSource)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let store = ChunkStore(root: vault)
        for entry in inside where entry.path != path && (entry.kind == "file" || entry.kind == "link") {
            let relative = String(entry.path.dropFirst(path.count + 1))
            let url = try destinationURL(destination, relative)
            try prepareDirectory(url.deletingLastPathComponent(), root: destination)
            if entry.kind == "link" {
                try writeLink(url, target: entry.target ?? "", name: entry.path)
            } else {
                try writeFile(url, entry: entry, store: store)
            }
            if entry.mtimeNS != 0 { applyMtime(url.path, entry.mtimeNS) }
        }
        let directories = inside.filter { $0.kind == "dir" }.sorted { $0.path.count > $1.path.count }
        for entry in directories {
            let relative = entry.path == path ? "" : String(entry.path.dropFirst(path.count + 1))
            let url = relative.isEmpty ? destination : try destinationURL(destination, relative)
            if !relative.isEmpty {
                try prepareDirectory(url, root: destination)
            }
            chmod(url.path, mode_t(entry.mode))
            if entry.mtimeNS != 0 { applyMtime(url.path, entry.mtimeNS) }
        }
    }

    static func delete(vault: URL, id: String) throws -> Int64 {
        guard SnapshotID.valid(id) else { throw ChronicleError.fail("Unknown version.") }
        let lock = try VaultLock(url: vault.appendingPathComponent("lock"))
        defer { lock.release() }
        let directory = vault.appendingPathComponent("snapshots")
        let body = directory.appendingPathComponent(id + ".json")
        if !FileManager.default.fileExists(atPath: body.path) {
            throw ChronicleError.fail("That version is already gone.")
        }
        // Read the time before the head is removed. The log uses the same record a thinning pass does.
        let created = pinFromHead(vault, id).created
        try FileManager.default.removeItem(at: body)
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(id + ".head.json"))
        invalidateTotals(vault.path)
        let removed = [PrunedVersion(id: id, created: created)]
        do {
            let result = try collectGarbage(vault)
            recordThinning(
                vault,
                PruneResult(removed: removed, freed: result.freed, complete: result.complete),
                at: Date()
            )
            guard result.complete else {
                throw ChronicleError.fail("That version was deleted. Unused chunks were left in place because another version could not be read.")
            }
            return result.freed
        } catch let error as ChronicleError where error.code == .versionListUnreadable {
            recordThinning(vault, PruneResult(removed: removed, freed: 0, complete: false), at: Date())
            throw ChronicleError.fail("That version was deleted. Unused chunks were left in place because the version list could not be read.")
        }
    }

    static func verifyHistory(vault: URL, progress: ((String) -> Void)? = nil) throws -> HistoryCheck {
        let lock = try VaultLock(url: vault.appendingPathComponent("lock"))
        defer { lock.release() }
        let names = try snapshotDirectoryNames(vault)
        var users: [String: [String]] = [:]
        var problems: [HistoryCheck.Problem] = []
        var versionCount = 0
        for name in names.sorted() where name.hasSuffix(".json") && !name.hasSuffix(".head.json") {
            let id = String(name.dropLast(".json".count))
            guard SnapshotID.valid(id) else { continue }
            versionCount += 1
            progress?(id)
            let stored: StoredSnapshot
            do {
                stored = try readStored(vault, id)
            } catch {
                problems.append(HistoryCheck.Problem(hash: id, kind: "manifest", versions: [id]))
                continue
            }
            var seen = Set<String>()
            let inline = stored.files ?? []
            if !inline.isEmpty {
                for file in inline {
                    for hash in file.chunks where Digest.isHash(hash) && seen.insert(hash).inserted {
                        users[hash, default: []].append(id)
                    }
                }
            }
            if let tree = stored.tree, !tree.isEmpty {
                let walked = walkTree(vault, tree)
                if inline.isEmpty {
                    for hash in walked.chunks where seen.insert(hash).inserted {
                        users[hash, default: []].append(id)
                    }
                }
                for problem in walked.problems {
                    if let index = problems.firstIndex(where: { $0.hash == problem.hash && $0.kind == problem.kind }) {
                        if !problems[index].versions.contains(id) {
                            problems[index].versions.append(id)
                        }
                    } else {
                        problems.append(HistoryCheck.Problem(hash: problem.hash, kind: problem.kind, versions: [id]))
                    }
                }
            }
        }
        let store = ChunkStore(root: vault)
        for hash in users.keys.sorted() {
            progress?(String(hash.prefix(12)))
            let kind = store.check(hash)
            if kind == "ok" { continue }
            if kind == "damaged" { store.quarantine(hash) }
            problems.append(HistoryCheck.Problem(hash: hash, kind: kind, versions: users[hash] ?? []))
        }
        return HistoryCheck(versionCount: versionCount, chunkCount: users.count, problems: problems)
    }

    /// Launch maintenance. `recount` is set when stored bytes changed and the version list did not.
    struct HealOutcome {
        var pruned: PruneResult
        var recount: Bool
    }

    @discardableResult
    static func heal(_ vault: URL) throws -> PruneResult {
        try healOutcome(vault).pruned
    }

    static func healOutcome(_ vault: URL) throws -> HealOutcome {
        guard FileManager.default.fileExists(atPath: vault.path) else {
            return HealOutcome(pruned: .none, recount: false)
        }
        let lock = try VaultLock(url: vault.appendingPathComponent("lock"))
        defer { lock.release() }
        return try healUnlocked(vault, pruneHistory: true)
    }

    static func clean(_ vault: URL) throws -> CleanResult {
        let lock = try VaultLock(url: vault.appendingPathComponent("lock"))
        defer { lock.release() }
        let thinned = (try? pruneUnlocked(vault, now: Date())) ?? .none
        let result = try collectGarbage(vault)
        guard result.complete else {
            throw ChronicleError.fail("A version could not be read, so unused chunks were left in place.")
        }
        try? FileManager.default.removeItem(at: vault.appendingPathComponent("pending"))
        invalidateTotals(vault.path)
        return CleanResult(freed: thinned.freed + result.freed, thinning: thinned)
    }

    /// Copies a history onto another folder or drive and checks that copy.
    /// `commit` saves the new location. The original is removed only after that returns.
    static func relocate(from: URL, to: URL, commit: () throws -> Void = {}) throws {
        let source = from.resolvingSymlinksInPath().standardizedFileURL
        let dest = to.resolvingSymlinksInPath().standardizedFileURL
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw ChronicleError.fail("Snapshots are unavailable. Plug the drive back in.")
        }
        if source.path == dest.path { return }
        if PathGuard.isInside(dest.path, of: source.path) || PathGuard.isInside(source.path, of: dest.path) {
            throw ChronicleError.fail("Choose a place outside the current snapshots.")
        }
        let lock = try VaultLock(url: source.appendingPathComponent("lock"))
        defer { lock.release() }
        let parent = dest.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: dest.path) {
            let items = (try FileManager.default.contentsOfDirectory(at: dest, includingPropertiesForKeys: nil))
                .filter { $0.lastPathComponent != ".DS_Store" }
            guard items.isEmpty else {
                throw ChronicleError.fail("That folder already has files in it.")
            }
            try FileManager.default.removeItem(at: dest)
        }
        let temp = parent.appendingPathComponent(".chronicle-moving-\(UUID().uuidString)", isDirectory: true)
        var published = false
        defer {
            if !published {
                try? FileManager.default.removeItem(at: temp)
            }
        }
        let hadFormat = FileManager.default.fileExists(atPath: source.appendingPathComponent("FORMAT").path)
        try copyVault(from: source, to: temp)
        if consumeFault(.droppingCopiedVersion) {
            try dropOneCopiedVersion(temp)
        }
        if hadFormat { try requireFormat(temp) }
        let report: HistoryCheck
        do {
            report = try verifyHistory(vault: temp)
        } catch {
            throw ChronicleError.fail("The copy is not intact. The original history was left where it is. \(error.localizedDescription)")
        }
        if !report.problems.isEmpty {
            throw ChronicleError.fail("The copy is not intact. The original history was left where it is. \(report.summary)")
        }
        let sourceIDs: Set<String>
        let copyIDs: Set<String>
        do {
            sourceIDs = try snapshotIDs(source)
            copyIDs = try snapshotIDs(temp)
        } catch {
            throw ChronicleError.fail("The copy is not intact. The original history was left where it is. \(error.localizedDescription)")
        }
        if sourceIDs != copyIDs {
            throw ChronicleError.fail("The copy does not have the same versions. The original history was left where it is.")
        }
        try FileManager.default.moveItem(at: temp, to: dest)
        published = true
        do {
            try commit()
        } catch {
            try? FileManager.default.removeItem(at: dest)
            throw error
        }
        do {
            try removeVault(source)
        } catch {
            throw ChronicleError.fail("Snapshots are in \(dest.path). The old copy is still on disk.")
        }
        invalidateTotals(source.path)
        invalidateTotals(dest.path)
        discardRowGlances(source)
    }

    /// File by file, so a failure mid-copy can delete the partial folder and leave the original.
    private static func copyVault(from source: URL, to dest: URL) throws {
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let root = source.standardizedFileURL.path
        guard let enumerator = FileManager.default.enumerator(
            at: source,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else {
            throw ChronicleError.fail("The snapshots could not be copied.")
        }
        var copiedFile = false
        for case let item as URL in enumerator {
            let relative = try vaultRelative(item, root: root)
            if relative.isEmpty { continue }
            let target = dest.appendingPathComponent(relative)
            let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values.isDirectory == true && values.isSymbolicLink != true {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: item, to: target)
            if !copiedFile {
                copiedFile = true
                try checkFault(.copyingHistory)
            }
        }
    }

    /// A path under `root`, using the path the enumerator returned or its resolved form.
    private static func vaultRelative(_ item: URL, root: String) throws -> String {
        let itemPath = item.standardizedFileURL.path
        if itemPath == root { return "" }
        if itemPath.hasPrefix(root + "/") {
            return String(itemPath.dropFirst(root.count + 1))
        }
        let resolvedRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedItem = item.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent(item.lastPathComponent).path
        if resolvedItem == resolvedRoot { return "" }
        if resolvedItem.hasPrefix(resolvedRoot + "/") {
            return String(resolvedItem.dropFirst(resolvedRoot.count + 1))
        }
        throw ChronicleError.fail("The snapshots could not be copied.")
    }

    /// Names in `snapshots/`. A missing directory has no versions. A read error is not an empty list.
    private static func snapshotDirectoryNames(_ vault: URL) throws -> [String] {
        let directory = vault.appendingPathComponent("snapshots")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) else {
            return []
        }
        guard isDirectory.boolValue else {
            throw ChronicleError.versionListUnreadable
        }
        do {
            return try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            throw ChronicleError.versionListUnreadable
        }
    }

    private static func snapshotIDs(_ vault: URL) throws -> Set<String> {
        var ids = Set<String>()
        for name in try snapshotDirectoryNames(vault) where name.hasSuffix(".json") && !name.hasSuffix(".head.json") {
            let id = String(name.dropLast(".json".count))
            guard SnapshotID.valid(id) else { continue }
            ids.insert(id)
        }
        return ids
    }

    private static func dropOneCopiedVersion(_ vault: URL) throws {
        let directory = vault.appendingPathComponent("snapshots")
        let names = try snapshotDirectoryNames(vault)
        guard let name = names.first(where: { name in
            guard name.hasSuffix(".json"), !name.hasSuffix(".head.json") else { return false }
            return SnapshotID.valid(String(name.dropLast(".json".count)))
        }) else {
            throw ChronicleError.fail("Simulated failure.")
        }
        try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
    }

    private static func consumeFault(_ point: SnapshotFault) -> Bool {
        guard fault == point else { return false }
        fault = nil
        return true
    }

    private static func requireFormat(_ vault: URL) throws {
        let text = (try? String(contentsOf: vault.appendingPathComponent("FORMAT"), encoding: .utf8)) ?? ""
        guard text.trimmingCharacters(in: .whitespacesAndNewlines) == AppInfo.format else {
            throw ChronicleError.fail("The snapshots did not arrive intact.")
        }
    }

    static func removeVault(_ vault: URL) throws {
        let format = vault.appendingPathComponent("FORMAT")
        let text = (try? String(contentsOf: format, encoding: .utf8)) ?? ""
        guard text.trimmingCharacters(in: .whitespacesAndNewlines) == AppInfo.format else {
            throw ChronicleError.fail("Refusing to delete a folder that is not a Chronicle history.")
        }
        try FileManager.default.removeItem(at: vault)
    }

    /// Freed bytes, and whether every version file was read.
    /// An incomplete scan must not delete a chunk: the unreadable version may name it.
    private struct GarbageResult {
        var freed: Int64
        var complete: Bool
    }

    private static func healUnlocked(_ vault: URL, pruneHistory: Bool = false) throws -> HealOutcome {
        let names: [String]
        do {
            names = try snapshotDirectoryNames(vault)
        } catch {
            // An unreadable version list is not an empty one. Leave every chunk.
            return HealOutcome(pruned: .none, recount: false)
        }
        let directory = vault.appendingPathComponent("snapshots")
        for name in names where name.hasSuffix(".partial") {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        for name in names where name.hasSuffix(".head.json") && !name.contains(".partial") {
            let id = String(name.dropLast(".head.json".count))
            guard SnapshotID.valid(id), !names.contains(id + ".json") else { continue }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        var recount = false
        let pending = vault.appendingPathComponent("pending")
        if FileManager.default.fileExists(atPath: pending.path) {
            let result = try collectGarbage(vault)
            invalidateTotals(vault.path)
            recount = true
            if result.complete {
                try? FileManager.default.removeItem(at: pending)
            }
        }
        if pruneHistory {
            let pruned = (try? pruneUnlocked(vault, now: Date())) ?? .none
            if pruned.count > 0 { invalidateTotals(vault.path) }
            return HealOutcome(pruned: pruned, recount: recount || pruned.count > 0)
        }
        return HealOutcome(pruned: .none, recount: recount)
    }

    /// Hashes named by a published version. `complete` is false when a version or a directory record could not be read.
    /// The caller then deletes nothing: the unreadable version may name the hash.
    /// File-private so a failed snapshot can ask which hashes an older version still names.
    fileprivate struct LiveNames {
        var chunks = Set<String>()
        var trees = Set<String>()
        var complete = true
    }

    /// One directory record, reduced to the names thinning needs. The JSON is not kept.
    private struct DirFacts {
        var children: [String]
        var chunks: [String]
        var problem: Bool
    }

    fileprivate static func referencedNames(_ vault: URL) throws -> LiveNames {
        let names = try snapshotDirectoryNames(vault)
        var live = LiveNames()
        var cache: [String: DirFacts] = [:]
        var walked = Set<String>()
        var chunksTaken = Set<String>()
        var reads = 0

        func facts(_ hash: String) -> DirFacts {
            if let cached = cache[hash] { return cached }
            pauseForFolderRead()
            reads += 1
            var children: [String] = []
            var chunks: [String] = []
            var problem = false
            do {
                let nodes = try readNodes(vault, hash)
                children.reserveCapacity(nodes.count)
                for node in nodes {
                    if node.kind == "dir" {
                        if let child = node.tree {
                            children.append(child)
                        } else {
                            problem = true
                        }
                    } else if node.kind != "link" {
                        for chunk in node.chunks ?? [] where Digest.isHash(chunk) {
                            chunks.append(chunk)
                        }
                    }
                }
            } catch {
                problem = true
            }
            let info = DirFacts(children: children, chunks: chunks, problem: problem)
            cache[hash] = info
            return info
        }

        // A directory already walked is not read again. Chunks are taken only for a version
        // whose file list is empty, because an inline list is the record of that version.
        func walk(_ root: String, collectChunks: Bool) {
            var pending = [root]
            while let hash = pending.popLast() {
                if !Digest.isHash(hash) {
                    live.complete = false
                    continue
                }
                live.trees.insert(hash)
                let info = facts(hash)
                if info.problem { live.complete = false }
                let takeChunks = collectChunks && chunksTaken.insert(hash).inserted
                if takeChunks {
                    live.chunks.formUnion(info.chunks)
                }
                if walked.insert(hash).inserted || takeChunks {
                    pending.append(contentsOf: info.children)
                }
            }
        }

        for name in names where name.hasSuffix(".json") && !name.hasSuffix(".head.json") {
            pauseForFolderRead()
            let id = String(name.dropLast(".json".count))
            guard SnapshotID.valid(id) else { continue }
            do {
                let stored = try readStored(vault, id)
                let inline = stored.files ?? []
                if !inline.isEmpty {
                    for file in inline {
                        for hash in file.chunks where Digest.isHash(hash) {
                            live.chunks.insert(hash)
                        }
                    }
                }
                if let tree = stored.tree, !tree.isEmpty {
                    walk(tree, collectChunks: inline.isEmpty)
                }
            } catch {
                live.complete = false
            }
        }
        gcDirectoryReads = reads
        return live
    }

    private static func collectGarbage(_ vault: URL) throws -> GarbageResult {
        let live = try referencedNames(vault)
        let freed = reclaim(vault.appendingPathComponent("chunks"), live: live.chunks, complete: live.complete)
            + reclaim(vault.appendingPathComponent("trees"), live: live.trees, complete: live.complete)
        return GarbageResult(freed: freed, complete: live.complete)
    }

    /// Deletes partial names always. Deletes an unreferenced hash only when every version was read.
    private static func reclaim(_ root: URL, live: Set<String>, complete: Bool) -> Int64 {
        if let freed = reclaimFast(root.path, live: live, complete: complete) {
            return freed
        }
        return reclaimEnumerated(root, live: live, complete: complete)
    }

    /// True when this name is a partial, an unreferenced hash, or a damaged file that can go.
    private static func reclaimDecision(
        name: String,
        siblingExists: Bool,
        live: Set<String>,
        complete: Bool
    ) -> Bool {
        if name.hasSuffix(".partial") { return true }
        if complete && Digest.isHash(name) && !live.contains(name) { return true }
        guard let hash = damagedStem(name), Digest.isHash(hash) else { return false }
        if siblingExists { return true }
        return complete && !live.contains(hash)
    }

    /// One directory listing. Nil means this volume cannot list that way.
    private static func bulkNames(_ path: String) -> [(name: String, type: UInt32, size: Int64)]? {
        let fd = open(path, O_RDONLY | O_DIRECTORY)
        if fd < 0 { return nil }
        defer { close(fd) }
        var list = attrlist(
            bitmapcount: u_short(ATTR_BIT_MAP_COUNT),
            reserved: 0,
            commonattr: attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
                | attrgroup_t(ATTR_CMN_NAME)
                | attrgroup_t(ATTR_CMN_OBJTYPE)
                | attrgroup_t(ATTR_CMN_ERROR),
            volattr: 0,
            dirattr: 0,
            fileattr: attrgroup_t(ATTR_FILE_DATALENGTH),
            forkattr: 0
        )
        let capacity = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: capacity)
        var items: [(name: String, type: UInt32, size: Int64)] = []
        while true {
            pauseForFolderRead()
            let count = buffer.withUnsafeMutableBytes { raw -> Int32 in
                guard let base = raw.baseAddress else { return -1 }
                return getattrlistbulk(fd, &list, base, capacity, 0)
            }
            if count < 0 { return nil }
            if count == 0 { break }
            var offset = 0
            for _ in 0..<count {
                guard offset + 4 <= buffer.count else { break }
                let length = Int(buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) })
                guard length >= 4, offset + length <= buffer.count else { break }
                if let item = bulkItem(buffer, start: offset, length: length) {
                    items.append(item)
                }
                offset += length
            }
        }
        return items
    }

    /// Lists each shard in one pass, then unlinks. A volume that cannot list this way returns nil.
    private static func reclaimFast(_ path: String, live: Set<String>, complete: Bool) -> Int64? {
        guard let items = bulkNames(path) else { return nil }
        var freed: Int64 = 0
        for item in items where item.type == 2 {
            let child = path + "/" + item.name
            if let nested = reclaimFast(child, live: live, complete: complete) {
                freed += nested
            } else {
                freed += reclaimEnumerated(URL(fileURLWithPath: child, isDirectory: true), live: live, complete: complete)
            }
        }
        var present = Set<String>()
        present.reserveCapacity(items.count)
        for item in items { present.insert(item.name) }
        for item in items where item.type == 1 {
            let sibling = damagedStem(item.name).map { present.contains($0) } ?? false
            guard reclaimDecision(name: item.name, siblingExists: sibling, live: live, complete: complete) else { continue }
            let full = path + "/" + item.name
            let removed = full.withCString { unlink($0) == 0 }
            if removed { freed += item.size }
        }
        return freed
    }

    private static func reclaimEnumerated(_ root: URL, live: Set<String>, complete: Bool) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: []
        ) else {
            return 0
        }
        var freed: Int64 = 0
        for case let url as URL in enumerator {
            pauseForFolderRead()
            let name = url.lastPathComponent
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true else { continue }
            let sibling: Bool
            if let hash = damagedStem(name) {
                sibling = FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent(hash).path)
            } else {
                sibling = false
            }
            if reclaimDecision(name: name, siblingExists: sibling, live: live, complete: complete) {
                let size = Int64(values?.fileSize ?? 0)
                try? FileManager.default.removeItem(at: url)
                freed += size
            }
        }
        return freed
    }

    /// `<hash>.damaged` keeps the bad bytes until a good copy of that chunk is stored again.
    private static func damagedStem(_ name: String) -> String? {
        let suffix = ".damaged"
        guard name.hasSuffix(suffix) else { return nil }
        return String(name.dropLast(suffix.count))
    }

    private static func checkFault(_ point: SnapshotFault) throws {
        guard fault == point else { return }
        fault = nil
        throw ChronicleError.fail("Simulated failure.")
    }

    /// One name inside a directory record. The hash is of this JSON, so an unchanged directory is stored once.
    private struct TreeNode: Codable {
        var name: String
        var kind: String
        var mode: UInt32
        var mtimeNS: Int64
        var size: Int64?
        var chunks: [String]?
        var lengths: [Int]?
        var target: String?
        var tree: String?

        enum CodingKeys: String, CodingKey {
            case name, kind, mode, mtimeNS, size, chunks, lengths, target, tree
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encode(kind, forKey: .kind)
            try container.encode(mode, forKey: .mode)
            try container.encode(mtimeNS, forKey: .mtimeNS)
            try container.encodeIfPresent(size, forKey: .size)
            try container.encodeIfPresent(chunks, forKey: .chunks)
            try container.encodeIfPresent(lengths, forKey: .lengths)
            try container.encodeIfPresent(target, forKey: .target)
            try container.encodeIfPresent(tree, forKey: .tree)
        }

        init(name: String, kind: String, mode: UInt32, mtimeNS: Int64, size: Int64?, chunks: [String]?, lengths: [Int]?, target: String?, tree: String?) {
            self.name = name
            self.kind = kind
            self.mode = mode
            self.mtimeNS = mtimeNS
            self.size = size
            self.chunks = chunks
            self.lengths = lengths
            self.target = target
            self.tree = tree
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            kind = try container.decode(String.self, forKey: .kind)
            mode = try container.decode(UInt32.self, forKey: .mode)
            mtimeNS = try container.decode(Int64.self, forKey: .mtimeNS)
            size = try container.decodeIfPresent(Int64.self, forKey: .size)
            chunks = try container.decodeIfPresent([String].self, forKey: .chunks)
            lengths = try container.decodeIfPresent([Int].self, forKey: .lengths)
            target = try container.decodeIfPresent(String.self, forKey: .target)
            tree = try container.decodeIfPresent(String.self, forKey: .tree)
        }
    }

    /// The version file. `files` is omitted when `tree` holds the directory records.
    private struct StoredSnapshot: Codable {
        var format: String
        var id: String
        var parent: String?
        var created: String
        var label: String
        var reason: String
        var source: String
        var files: [Entry]?
        var tree: String?
        var skipped: [String]
        var stats: SnapshotStats

        enum CodingKeys: String, CodingKey {
            case format, id, parent, created, label, reason, source, files, tree, skipped, stats
        }

        init(_ snap: Snapshot, inlineFiles: Bool) {
            format = snap.format
            id = snap.id
            parent = snap.parent
            created = snap.created
            label = snap.label
            reason = snap.reason
            source = snap.source
            files = inlineFiles ? snap.files : nil
            tree = snap.tree
            skipped = snap.skipped
            stats = snap.stats
        }

        func snapshot() -> Snapshot {
            Snapshot(
                format: format,
                id: id,
                parent: parent,
                created: created,
                label: label,
                reason: reason,
                source: source,
                files: files ?? [],
                skipped: skipped,
                stats: stats,
                tree: tree
            )
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            format = try container.decode(String.self, forKey: .format)
            id = try container.decode(String.self, forKey: .id)
            parent = try container.decodeIfPresent(String.self, forKey: .parent)
            created = try container.decode(String.self, forKey: .created)
            label = try container.decodeIfPresent(String.self, forKey: .label) ?? ""
            reason = try container.decodeIfPresent(String.self, forKey: .reason) ?? ""
            source = try container.decodeIfPresent(String.self, forKey: .source) ?? ""
            files = try container.decodeIfPresent([Entry].self, forKey: .files)
            tree = try container.decodeIfPresent(String.self, forKey: .tree)
            skipped = try container.decodeIfPresent([String].self, forKey: .skipped) ?? []
            stats = try container.decodeIfPresent(SnapshotStats.self, forKey: .stats) ?? SnapshotStats()
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(format, forKey: .format)
            try container.encode(id, forKey: .id)
            try container.encode(parent, forKey: .parent)
            try container.encode(created, forKey: .created)
            try container.encode(label, forKey: .label)
            try container.encode(reason, forKey: .reason)
            try container.encode(source, forKey: .source)
            try container.encodeIfPresent(files, forKey: .files)
            try container.encodeIfPresent(tree, forKey: .tree)
            try container.encode(skipped, forKey: .skipped)
            try container.encode(stats, forKey: .stats)
        }
    }

    private struct TreeWalk {
        var chunks = Set<String>()
        var trees = Set<String>()
        var problems: [(hash: String, kind: String)] = []
    }

    /// Last 24 hours: every version. The next 30 days: the oldest version in each UTC hour.
    /// Older than that: the oldest version of each UTC day. The newest version always stays.
    /// A label, a manual snapshot, or a version file that cannot be read stays as well,
    /// and does not take that hour or day slot.
    enum Retention {
        struct Pin: Equatable {
            var id: String
            var label: String = ""
            var reason: String = ""
            var protect: Bool = false
            var created: Date? = nil

            var pinned: Bool {
                if protect || reason == "manual" { return true }
                return !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }

        static func keep(_ ids: [String], now: Date) -> Set<String> {
            keep(ids.map { Pin(id: $0) }, now: now)
        }

        static func keep(_ pins: [Pin], now: Date) -> Set<String> {
            let day: TimeInterval = 24 * 60 * 60
            let month = 30 * day
            var kept = Set<String>()
            var dated: [(pin: Pin, date: Date)] = []
            for pin in pins {
                guard let date = date(from: pin.id) else {
                    kept.insert(pin.id)
                    continue
                }
                dated.append((pin, date))
            }
            dated.sort { lhs, rhs in
                if lhs.date == rhs.date { return lhs.pin.id < rhs.pin.id }
                return lhs.date < rhs.date
            }
            var seenHour = Set<String>()
            var seenDay = Set<String>()
            let newest = dated.last?.pin.id
            for item in dated {
                if item.pin.pinned {
                    kept.insert(item.pin.id)
                    continue
                }
                let age = now.timeIntervalSince(item.date)
                if item.pin.id == newest || age < day {
                    kept.insert(item.pin.id)
                    continue
                }
                if age < month {
                    let hour = String(item.pin.id.prefix(11))
                    if seenHour.insert(hour).inserted { kept.insert(item.pin.id) }
                } else {
                    let dayKey = String(item.pin.id.prefix(8))
                    if seenDay.insert(dayKey).inserted { kept.insert(item.pin.id) }
                }
            }
            return kept
        }

        static func date(from id: String) -> Date? {
            guard SnapshotID.valid(id) else { return nil }
            let chars = Array(id.prefix(15))
            func number(_ range: Range<Int>) -> Int? {
                Int(String(chars[range]))
            }
            guard chars.count == 15,
                  let year = number(0..<4), let month = number(4..<6), let day = number(6..<8),
                  let hour = number(9..<11), let minute = number(11..<13), let second = number(13..<15),
                  (1...12).contains(month), (1...31).contains(day),
                  (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second) else {
                return nil
            }
            var parts = DateComponents()
            parts.calendar = Calendar(identifier: .gregorian)
            parts.timeZone = TimeZone(secondsFromGMT: 0)
            parts.year = year
            parts.month = month
            parts.day = day
            parts.hour = hour
            parts.minute = minute
            parts.second = second
            return parts.date
        }
    }

    /// Drops versions outside the retention ladder and then frees records no remaining version names.
    static func prune(vault: URL, now: Date = Date()) throws -> PruneResult {
        let lock = try VaultLock(url: vault.appendingPathComponent("lock"))
        defer { lock.release() }
        return try pruneUnlocked(vault, now: now)
    }

    private static func pruneUnlocked(_ vault: URL, now: Date) throws -> PruneResult {
        let ids = try snapshotIDs(vault)
        var pins: [Retention.Pin] = []
        pins.reserveCapacity(ids.count)
        for id in ids {
            pins.append(pinFromHead(vault, id))
        }
        let kept = Retention.keep(pins, now: now)
        let directory = vault.appendingPathComponent("snapshots")
        var removed: [PrunedVersion] = []
        for pin in pins where !kept.contains(pin.id) {
            let body = directory.appendingPathComponent(pin.id + ".json")
            if FileManager.default.fileExists(atPath: body.path) {
                try FileManager.default.removeItem(at: body)
                removed.append(PrunedVersion(id: pin.id, created: pin.created))
            }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(pin.id + ".head.json"))
        }
        removed.sort { lhs, rhs in
            switch (lhs.created, rhs.created) {
            case let (left?, right?):
                if left == right { return lhs.id < rhs.id }
                return left < right
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return lhs.id < rhs.id
            }
        }
        guard !removed.isEmpty else { return .none }
        let result: PruneResult
        if let garbage = try? collectGarbage(vault) {
            result = PruneResult(removed: removed, freed: garbage.freed, complete: garbage.complete)
        } else {
            result = PruneResult(removed: removed, freed: 0, complete: false)
        }
        recordThinning(vault, result, at: now)
        return result
    }

    /// The log for one watched folder. A missing file has not started. An unreadable file is left as it is.
    static func thinningHistory(_ vault: URL) -> ThinningHistory {
        let url = vault.appendingPathComponent("thinning.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return .ready }
        guard let log = try? JSONFile.read(ThinningLog.self, from: url) else {
            return ThinningHistory(log: .empty, readable: false)
        }
        return ThinningHistory(log: log, readable: true)
    }

    /// A log that will not parse is left in place, so a bad read does not start the total over.
    private static func recordThinning(_ vault: URL, _ result: PruneResult, at now: Date) {
        guard result.count > 0 else { return }
        let url = vault.appendingPathComponent("thinning.json")
        let current: ThinningLog
        if FileManager.default.fileExists(atPath: url.path) {
            guard let loaded = try? JSONFile.read(ThinningLog.self, from: url) else { return }
            current = loaded
        } else {
            current = .empty
        }
        try? JSONFile.write(current.recording(result, at: now), to: url, pretty: false)
    }

    /// Label and reason live in the head. The version body is not opened.
    /// A head that cannot be read stays, so a label is not lost with it.
    private static func pinFromHead(_ vault: URL, _ id: String) -> Retention.Pin {
        let url = vault.appendingPathComponent("snapshots").appendingPathComponent(id + ".head.json")
        guard let head = try? JSONFile.read(SnapshotHead.self, from: url), head.id == id else {
            return Retention.Pin(id: id, protect: true, created: Retention.date(from: id))
        }
        let created = TimeText.parse(head.created) ?? Retention.date(from: id)
        return Retention.Pin(id: id, label: head.label, reason: head.reason, created: created)
    }

    private static func readStored(_ vault: URL, _ id: String) throws -> StoredSnapshot {
        guard SnapshotID.valid(id) else { throw ChronicleError.fail("Unknown version.") }
        let url = vault.appendingPathComponent("snapshots").appendingPathComponent(id + ".json")
        if !FileManager.default.fileExists(atPath: url.path) {
            throw ChronicleError.fail("That version is already gone.")
        }
        let stored = try JSONFile.read(StoredSnapshot.self, from: url)
        if stored.format != AppInfo.format || stored.id != id {
            throw ChronicleError.fail("Version \(id) does not belong to this history.")
        }
        return stored
    }

    private static func parentPath(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    private static func leafName(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    /// Builds directory records from the leaves up. Identical contents keep one hash.
    private static func writeTrees(_ files: [Entry], store: TreeStore, root: String = "") throws -> String {
        var byParent: [String: [Entry]] = [:]
        var knownDirs = Set(files.filter { $0.kind == "dir" }.map(\.path))
        knownDirs.insert("")
        for entry in files {
            var parent = parentPath(entry.path)
            while !parent.isEmpty && !knownDirs.contains(parent) {
                let synthetic = Entry(
                    path: parent, kind: "dir", mode: 0o755, mtimeNS: 0,
                    size: 0, chunks: [], lengths: [], target: nil
                )
                byParent[parentPath(parent), default: []].append(synthetic)
                knownDirs.insert(parent)
                parent = parentPath(parent)
            }
        }
        for entry in files {
            byParent[parentPath(entry.path), default: []].append(entry)
        }
        func build(_ directory: String) throws -> String {
            var seen = Set<String>()
            var nodes: [TreeNode] = []
            let kids = (byParent[directory] ?? []).sorted { leafName($0.path) < leafName($1.path) }
            for entry in kids {
                let name = leafName(entry.path)
                if name.isEmpty || !seen.insert(name).inserted { continue }
                if entry.kind == "dir" {
                    let child = try build(entry.path)
                    nodes.append(TreeNode(
                        name: name, kind: "dir", mode: entry.mode, mtimeNS: entry.mtimeNS,
                        size: nil, chunks: nil, lengths: nil, target: nil, tree: child
                    ))
                } else if entry.kind == "link" {
                    nodes.append(TreeNode(
                        name: name, kind: "link", mode: entry.mode, mtimeNS: entry.mtimeNS,
                        size: entry.size, chunks: nil, lengths: nil, target: entry.target ?? "", tree: nil
                    ))
                } else {
                    nodes.append(TreeNode(
                        name: name, kind: "file", mode: entry.mode, mtimeNS: entry.mtimeNS,
                        size: entry.size, chunks: entry.chunks, lengths: entry.lengths, target: nil, tree: nil
                    ))
                }
            }
            let data = try JSONFile.encoder(pretty: false).encode(nodes)
            return try store.put(data).hash
        }
        return try build(root)
    }

    private static func expandTree(_ vault: URL, _ root: String) throws -> [Entry] {
        let walked = walkTree(vault, root)
        if let problem = walked.problems.first {
            let word = problem.kind.hasPrefix("missing") ? "missing" : "damaged"
            throw ChronicleError.fail("A directory record is \(word).")
        }
        var files: [Entry] = []
        var stack: [(hash: String, prefix: String, chain: Set<String>)] = [(root, "", [])]
        while let next = stack.popLast() {
            pauseForFolderRead()
            if next.chain.contains(next.hash) {
                throw ChronicleError.fail("A directory record repeats itself.")
            }
            var chain = next.chain
            chain.insert(next.hash)
            let nodes: [TreeNode]
            do {
                nodes = try readNodes(vault, next.hash)
            } catch {
                throw ChronicleError.fail("A directory record is missing.")
            }
            for node in nodes {
                let path = next.prefix.isEmpty ? node.name : next.prefix + "/" + node.name
                guard RelPath.isSafe(path) else {
                    throw ChronicleError.fail("Refusing a path that leaves the folder.")
                }
                if node.kind == "dir" {
                    files.append(Entry(
                        path: path, kind: "dir", mode: node.mode, mtimeNS: node.mtimeNS,
                        size: 0, chunks: [], lengths: [], target: nil
                    ))
                    if let child = node.tree {
                        stack.append((child, path, chain))
                    }
                } else if node.kind == "link" {
                    files.append(Entry(
                        path: path, kind: "link", mode: node.mode, mtimeNS: node.mtimeNS,
                        size: node.size ?? 0, chunks: [], lengths: [], target: node.target ?? ""
                    ))
                } else {
                    files.append(Entry(
                        path: path, kind: "file", mode: node.mode, mtimeNS: node.mtimeNS,
                        size: node.size ?? 0, chunks: node.chunks ?? [], lengths: node.lengths ?? [], target: nil
                    ))
                }
            }
        }
        files.sort { $0.path < $1.path }
        return files
    }

    /// Reads a directory record and every record under it. A broken record is reported, not thrown.
    private static func walkTree(_ vault: URL, _ root: String) -> TreeWalk {
        var walk = TreeWalk()
        var pending = [root]
        while let hash = pending.popLast() {
            pauseForFolderRead()
            if !Digest.isHash(hash) {
                walk.problems.append((hash, "missing-directory"))
                continue
            }
            if !walk.trees.insert(hash).inserted { continue }
            let nodes: [TreeNode]
            do {
                nodes = try readNodes(vault, hash)
            } catch {
                let kind = TreeStore.status(vault, hash) == "missing" ? "missing-directory" : "damaged-directory"
                walk.problems.append((hash, kind))
                continue
            }
            for node in nodes {
                if node.kind == "dir" {
                    if let child = node.tree {
                        pending.append(child)
                    } else {
                        walk.problems.append((hash, "damaged-directory"))
                    }
                } else if node.kind != "link" {
                    for chunk in node.chunks ?? [] where Digest.isHash(chunk) {
                        walk.chunks.insert(chunk)
                    }
                }
            }
        }
        return walk
    }

    /// Writes the body beside the version list, then renames it into place.
    /// A crash or a thrown error before the rename leaves no version.
    private static func publishBody(_ snap: Snapshot, directory: URL) throws {
        let partial = directory.appendingPathComponent(snap.id + ".json.partial")
        let final = directory.appendingPathComponent(snap.id + ".json")
        if FileManager.default.fileExists(atPath: partial.path) {
            try? FileManager.default.removeItem(at: partial)
        }
        let data = try JSONFile.encoder(pretty: false).encode(StoredSnapshot(snap, inlineFiles: false))
        do {
            try data.write(to: partial, options: .atomic)
            do {
                try Durable.sync(partial.path)
                try Durable.force(partial.path)
            } catch {
                let detail = (error as? ChronicleError)?.message ?? error.localizedDescription
                throw ChronicleError.fail("Could not publish the version (\(detail)).")
            }
            try checkFault(.publishingManifest)
            try FileManager.default.moveItem(at: partial, to: final)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    private static func syncDurable(_ url: URL) throws {
        do {
            try Durable.sync(url.path)
        } catch {
            let detail = (error as? ChronicleError)?.message ?? error.localizedDescription
            throw ChronicleError.fail("Could not make the history durable (\(detail)).")
        }
    }

    /// True when the file can be opened. Permission and I/O failures count as unreadable.
    private static func canRead(_ path: String) -> Bool {
        let fd = open(path, O_RDONLY)
        if fd < 0 { return false }
        close(fd)
        return true
    }

    /// One directory in memory at a time. A large folder must not keep every chunk id.
    private struct FolderScan {
        var rootTree: String
        var skipped: [String]
        var stats: SnapshotStats
        var carried: Set<String>
        var unread: Set<String>
    }

    /// The previous version, without the expanded file list when it is stored as a tree.
    private enum PriorHistory {
        case none
        case blank(id: String, skipped: [String])
        case inline(id: String, files: [Entry], kids: [String: [String: Entry]], skipped: [String])
        case tree(id: String, root: String, skipped: [String])

        var id: String? {
            switch self {
            case .none: return nil
            case .blank(let id, _): return id
            case .inline(let id, _, _, _): return id
            case .tree(let id, _, _): return id
            }
        }

        var skipped: [String] {
            switch self {
            case .none: return []
            case .blank(_, let skipped): return skipped
            case .inline(_, _, _, let skipped): return skipped
            case .tree(_, _, let skipped): return skipped
            }
        }
    }

    /// The newest version that can still be read. A damaged newest file is skipped.
    /// A tree is checked one directory at a time, so the chunk ids are not collected.
    private static func newestParent(_ vault: URL) throws -> PriorHistory {
        for head in try listHeads(vault) {
            guard let stored = try? readStored(vault, head.id) else { continue }
            let inline = stored.files ?? []
            if !inline.isEmpty {
                return .inline(id: stored.id, files: inline, kids: indexEntries(inline), skipped: stored.skipped)
            }
            if let tree = stored.tree, !tree.isEmpty {
                if treeIsReadable(vault, tree) {
                    return .tree(id: stored.id, root: tree, skipped: stored.skipped)
                }
                continue
            }
            return .blank(id: stored.id, skipped: stored.skipped)
        }
        return .none
    }

    private static func indexEntries(_ files: [Entry]) -> [String: [String: Entry]] {
        var kids: [String: [String: Entry]] = [:]
        for entry in files {
            let parent = parentPath(entry.path)
            let name = leafName(entry.path)
            if kids[parent] == nil { kids[parent] = [:] }
            if kids[parent]![name] == nil {
                kids[parent]![name] = entry
            }
        }
        return kids
    }

    /// True when every directory record can be read. Shared hashes are read again.
    /// The chunk ids inside those records are not kept.
    private static func treeIsReadable(_ vault: URL, _ root: String) -> Bool {
        if !Digest.isHash(root) { return false }
        var pending: [(hash: String, chain: Set<String>)] = [(root, [])]
        while let next = pending.popLast() {
            if next.chain.contains(next.hash) { return false }
            let nodes: [TreeNode]
            do {
                nodes = try readNodes(vault, next.hash)
            } catch {
                return false
            }
            var chain = next.chain
            chain.insert(next.hash)
            for node in nodes {
                if node.name.isEmpty || node.name == "." || node.name == ".." || node.name.contains("/") {
                    return false
                }
                if node.kind == "dir" {
                    guard let child = node.tree, Digest.isHash(child) else { return false }
                    pending.append((child, chain))
                }
            }
        }
        return true
    }

    private static func readNodes(_ vault: URL, _ hash: String) throws -> [TreeNode] {
        let data: Data
        do {
            data = try TreeStore.load(vault, hash)
        } catch {
            throw ChronicleError.fail("A directory record is missing.")
        }
        do {
            return try JSONDecoder().decode([TreeNode].self, from: data)
        } catch {
            throw ChronicleError.fail("A directory record is missing.")
        }
    }

    private static func nodeExists(_ vault: URL, _ root: String, _ path: String) throws -> Bool {
        var hash = root
        let parts = path.split(separator: "/").map(String.init)
        if parts.isEmpty { return false }
        for (index, part) in parts.enumerated() {
            let nodes = try readNodes(vault, hash)
            guard let node = nodes.first(where: { $0.name == part }) else { return false }
            if index == parts.count - 1 { return true }
            guard node.kind == "dir", let child = node.tree else { return false }
            hash = child
        }
        return false
    }

    private static func accessSets(
        _ parent: PriorHistory,
        vault: URL,
        skip: Set<String>
    ) throws -> (carried: Set<String>, unread: Set<String>) {
        switch parent {
        case .none:
            return ([], [])
        case .inline(_, let files, _, let skipped):
            return Snapshot.access(files: files, skipped: skipped, skip: skip)
        case .blank(_, let skipped):
            var unread = Set<String>()
            for path in skipped where !RelPath.isExcluded(path, names: skip) {
                unread.insert(path)
            }
            return ([], unread)
        case .tree(_, let root, let skipped):
            var carried = Set<String>()
            var unread = Set<String>()
            for path in skipped {
                if RelPath.isExcluded(path, names: skip) { continue }
                if try nodeExists(vault, root, path) {
                    carried.insert(path)
                } else {
                    unread.insert(path)
                }
            }
            return (carried, unread)
        }
    }

    /// The file list for a tree-format version. Inline versions still expand.
    static func listVersion(_ vault: URL, _ id: String) throws -> VersionBrowse {
        let stored = try readStored(vault, id)
        let inline = stored.files ?? []
        if !inline.isEmpty || stored.tree == nil || stored.tree?.isEmpty == true {
            return try browseExpanded(vault, id)
        }
        switch try browseParent(vault, of: stored) {
        case .inline:
            return try browseExpanded(vault, id)
        case .absent(let comparable):
            return try browseTrees(
                vault: vault,
                current: stored.tree ?? "",
                parent: nil,
                comparable: comparable,
                skipped: stored.skipped
            )
        case .tree(let hash):
            return try browseTrees(
                vault: vault,
                current: stored.tree ?? "",
                parent: hash,
                comparable: true,
                skipped: stored.skipped
            )
        }
    }

    /// The names in one directory. Opening it does not read the directories inside it.
    static func listDirectory(_ vault: URL, _ id: String, _ directory: String) throws -> [BrowserRow] {
        beginFolderRead()
        defer { endFolderRead() }
        if !directory.isEmpty && !RelPath.isSafe(directory) {
            throw ChronicleError.fail("Refusing a path that leaves the folder.")
        }
        let stored = try readStored(vault, id)
        let inline = stored.files ?? []
        if !inline.isEmpty || stored.tree == nil || stored.tree?.isEmpty == true {
            return direct(try browseExpanded(vault, id), directory)
        }
        guard let root = stored.tree else { return [] }
        let parent = cheapParent(vault, of: stored)
        let comparable = parent.comparable
        let access = try accessForDirectory(vault, root: root, directory: directory, skipped: stored.skipped)
        guard let currentHash = try directoryHash(vault, root: root, path: directory) else {
            guard comparable else { return [] }
            let gone = try removedDirectory(vault, directory: directory, parent: parent)
            return FileTree.sorted(gone)
        }
        let nodes = try readNodes(vault, currentHash)
        let previous = try parentNodes(vault, directory: directory, parent: parent, comparable: comparable)
        let rows = try rowsForDirectory(
            vault: vault,
            directory: directory,
            nodes: nodes,
            parentNodes: previous,
            comparable: comparable,
            carried: access.carried,
            unread: access.unread
        )
        return FileTree.sorted(rows)
    }

    /// Paths in this version that contain `needle`. Other files are not kept.
    static func findEntries(_ vault: URL, _ id: String, _ needle: String) throws -> VersionBrowse {
        let query = needle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return VersionBrowse(rows: [], folders: []) }
        beginFolderRead()
        defer { endFolderRead() }
        let stored = try readStored(vault, id)
        let inline = stored.files ?? []
        if !inline.isEmpty || stored.tree == nil || stored.tree?.isEmpty == true {
            let full = try browseExpanded(vault, id)
            return VersionBrowse(
                rows: full.rows.filter { $0.path.lowercased().contains(query) },
                folders: full.folders.filter { $0.lowercased().contains(query) }
            )
        }
        guard let root = stored.tree, !root.isEmpty else { return VersionBrowse(rows: [], folders: []) }
        let parent = cheapParent(vault, of: stored)
        let skip = Set((try? config(vault).skipNames) ?? VaultConfig.defaultSkip)
        var carried = Set<String>()
        var unread: [String] = []
        for path in stored.skipped {
            if RelPath.isExcluded(path, names: skip) { continue }
            if try nodeExists(vault, root, path) {
                carried.insert(path)
            } else {
                unread.append(path)
            }
        }
        let inlineChildren = parent.entries.map { indexEntries($0) }
        var rows: [BrowserRow] = []
        var folders: [String] = []
        var seen = Set<String>()
        struct Frame {
            var hash: String
            var parentHash: String?
            var prefix: String
            var chain: Set<String>
            var removed: Bool
        }
        var stack = [Frame(hash: root, parentHash: parent.root, prefix: "", chain: [], removed: false)]
        while let frame = stack.popLast() {
            if frame.chain.contains(frame.hash) {
                throw ChronicleError.fail("A directory record repeats itself.")
            }
            var chain = frame.chain
            chain.insert(frame.hash)
            let nodes = try readNodes(vault, frame.hash)
            if frame.removed {
                var names = Set<String>()
                for node in nodes {
                    if node.name.isEmpty || !names.insert(node.name).inserted { continue }
                    let path = frame.prefix.isEmpty ? node.name : frame.prefix + "/" + node.name
                    guard RelPath.isSafe(path) else {
                        throw ChronicleError.fail("Refusing a path that leaves the folder.")
                    }
                    if path.lowercased().contains(query), seen.insert(path).inserted {
                        rows.append(removedRow(path: path, node: node))
                    }
                    if node.kind == "dir", let child = node.tree, Digest.isHash(child) {
                        stack.append(Frame(hash: child, parentHash: nil, prefix: path, chain: chain, removed: true))
                    }
                }
                continue
            }
            var previous: [String: TreeNode] = [:]
            if parent.comparable, let parentHash = frame.parentHash {
                for node in try readNodes(vault, parentHash) where previous[node.name] == nil {
                    previous[node.name] = node
                }
            } else if parent.comparable, let children = inlineChildren?[frame.prefix] {
                for (name, entry) in children where previous[name] == nil {
                    previous[name] = node(from: entry)
                }
            }
            let listed = try rowsForDirectory(
                vault: vault,
                directory: frame.prefix,
                nodes: nodes,
                parentNodes: previous,
                comparable: parent.comparable,
                carried: carried,
                unread: unread
            )
            for row in listed where row.path.lowercased().contains(query) && seen.insert(row.path).inserted {
                rows.append(row)
                if row.kind == "dir" && row.change != "removed" {
                    folders.append(row.path)
                }
            }
            var names = Set<String>()
            for node in nodes {
                if node.name.isEmpty || !names.insert(node.name).inserted { continue }
                guard node.kind == "dir", let child = node.tree, Digest.isHash(child) else { continue }
                let path = frame.prefix.isEmpty ? node.name : frame.prefix + "/" + node.name
                let old = parent.comparable ? previous[node.name] : nil
                let parentChild = old?.kind == "dir" ? old?.tree : nil
                stack.append(Frame(hash: child, parentHash: parentChild, prefix: path, chain: chain, removed: false))
            }
            if parent.comparable {
                for (name, old) in previous where !names.contains(name) && old.kind == "dir" {
                    let path = frame.prefix.isEmpty ? name : frame.prefix + "/" + name
                    if let child = old.tree, Digest.isHash(child) {
                        stack.append(Frame(hash: child, parentHash: nil, prefix: path, chain: chain, removed: true))
                    } else if let entries = parent.entries {
                        for entry in entries where entry.path.hasPrefix(path + "/") && entry.path.lowercased().contains(query) {
                            if !seen.insert(entry.path).inserted { continue }
                            rows.append(BrowserRow(
                                path: entry.path,
                                kind: entry.kind,
                                change: "removed",
                                size: entry.kind == "dir" ? 0 : entry.size,
                                newBytes: 0,
                                chunkCount: entry.chunks.count
                            ))
                        }
                    }
                }
            }
        }
        rows.sort { $0.path < $1.path }
        folders.sort()
        return VersionBrowse(rows: rows, folders: folders)
    }

    /// Every folder recorded in the version. A removed folder is left out.
    static func foldersInVersion(_ vault: URL, _ id: String) throws -> [String] {
        beginFolderRead()
        defer { endFolderRead() }
        let stored = try readStored(vault, id)
        let inline = stored.files ?? []
        if !inline.isEmpty || stored.tree == nil || stored.tree?.isEmpty == true {
            return try browseExpanded(vault, id).folders
        }
        guard let root = stored.tree, !root.isEmpty else { return [] }
        var folders: [String] = []
        var stack: [(hash: String, prefix: String, chain: Set<String>)] = [(root, "", [])]
        while let next = stack.popLast() {
            if next.chain.contains(next.hash) {
                throw ChronicleError.fail("A directory record repeats itself.")
            }
            var chain = next.chain
            chain.insert(next.hash)
            var names = Set<String>()
            for node in try readNodes(vault, next.hash) {
                if node.name.isEmpty || !names.insert(node.name).inserted { continue }
                guard node.kind == "dir", let child = node.tree, Digest.isHash(child) else { continue }
                let path = next.prefix.isEmpty ? node.name : next.prefix + "/" + node.name
                guard RelPath.isSafe(path) else {
                    throw ChronicleError.fail("Refusing a path that leaves the folder.")
                }
                folders.append(path)
                stack.append((child, path, chain))
            }
        }
        folders.sort()
        return folders
    }

    private struct CheapParent {
        var comparable: Bool
        var root: String?
        var entries: [Entry]?
    }

    /// The parent version, without walking its tree. A missing root record tries an older version.
    private static func cheapParent(_ vault: URL, of stored: StoredSnapshot) -> CheapParent {
        guard let parentID = stored.parent else { return CheapParent(comparable: true, root: nil, entries: nil) }
        if let match = usableSnapshot(vault, parentID) { return match }
        let older = ((try? snapshotIDs(vault)) ?? []).filter { $0 < stored.id }.sorted()
        for id in older.reversed() {
            if let match = usableSnapshot(vault, id) { return match }
        }
        return CheapParent(comparable: false, root: nil, entries: nil)
    }

    private static func usableSnapshot(_ vault: URL, _ id: String) -> CheapParent? {
        guard let stored = try? readStored(vault, id) else { return nil }
        if let files = stored.files, !files.isEmpty {
            return CheapParent(comparable: true, root: nil, entries: files)
        }
        if let tree = stored.tree, !tree.isEmpty {
            guard treeRecordExists(vault, tree) else { return nil }
            return CheapParent(comparable: true, root: tree, entries: nil)
        }
        if (stored.files ?? []).isEmpty && (stored.tree ?? "").isEmpty {
            return CheapParent(comparable: true, root: nil, entries: nil)
        }
        return nil
    }

    /// The root record is present. This does not read or hash it.
    private static func treeRecordExists(_ vault: URL, _ hash: String) -> Bool {
        guard Digest.isHash(hash) else { return false }
        let url = vault
            .appendingPathComponent("trees")
            .appendingPathComponent(String(hash.prefix(2)))
            .appendingPathComponent(hash)
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// The directory record for `path`. An empty path is the root. A missing name is nil.
    /// A record that cannot be read throws. It is not treated as an empty parent.
    private static func directoryHash(_ vault: URL, root: String, path: String) throws -> String? {
        guard Digest.isHash(root) else { return nil }
        if path.isEmpty { return root }
        var hash = root
        for part in path.split(separator: "/").map(String.init) {
            let nodes = try readNodes(vault, hash)
            guard let node = nodes.first(where: { $0.name == part }),
                  node.kind == "dir",
                  let child = node.tree,
                  Digest.isHash(child) else { return nil }
            hash = child
        }
        return hash
    }

    private static func direct(_ browse: VersionBrowse, _ directory: String) -> [BrowserRow] {
        var rows: [BrowserRow] = []
        var seen = Set<String>()
        for row in browse.rows where parentPath(row.path) == directory {
            if !seen.insert(row.path).inserted { continue }
            rows.append(row)
        }
        for folder in browse.folders where parentPath(folder) == directory && !seen.contains(folder) {
            seen.insert(folder)
            rows.append(BrowserRow(path: folder, kind: "dir", change: "same", size: 0, newBytes: 0, chunkCount: 0))
        }
        return FileTree.sorted(rows)
    }

    private static func pathTouches(_ directory: String, _ path: String) -> Bool {
        if directory.isEmpty { return !path.contains("/") }
        if path == directory || parentPath(path) == directory { return true }
        return directory.hasPrefix(path + "/")
    }

    private static func accessForDirectory(
        _ vault: URL,
        root: String,
        directory: String,
        skipped: [String]
    ) throws -> (carried: Set<String>, unread: [String]) {
        let skip = Set((try? config(vault).skipNames) ?? VaultConfig.defaultSkip)
        var carried = Set<String>()
        var unread: [String] = []
        for path in skipped {
            if RelPath.isExcluded(path, names: skip) { continue }
            if !pathTouches(directory, path) { continue }
            if try nodeExists(vault, root, path) {
                carried.insert(path)
            } else {
                unread.append(path)
            }
        }
        return (carried, unread)
    }

    private static func parentNodes(
        _ vault: URL,
        directory: String,
        parent: CheapParent,
        comparable: Bool
    ) throws -> [String: TreeNode] {
        guard comparable else { return [:] }
        if let root = parent.root, let hash = try directoryHash(vault, root: root, path: directory) {
            var map: [String: TreeNode] = [:]
            for node in try readNodes(vault, hash) where map[node.name] == nil {
                map[node.name] = node
            }
            return map
        }
        guard let entries = parent.entries else { return [:] }
        var map: [String: TreeNode] = [:]
        for entry in entries where parentPath(entry.path) == directory {
            let name = leafName(entry.path)
            if name.isEmpty || map[name] != nil { continue }
            map[name] = node(from: entry)
        }
        return map
    }

    private static func removedDirectory(
        _ vault: URL,
        directory: String,
        parent: CheapParent
    ) throws -> [BrowserRow] {
        if let root = parent.root, let hash = try directoryHash(vault, root: root, path: directory) {
            return try removedRows(prefix: directory, nodes: readNodes(vault, hash))
        }
        guard let entries = parent.entries else { return [] }
        return try removedRows(prefix: directory, nodes: entries.filter { parentPath($0.path) == directory }.map(node(from:)))
    }

    private static func removedRows(prefix: String, nodes: [TreeNode]) throws -> [BrowserRow] {
        var rows: [BrowserRow] = []
        var seen = Set<String>()
        for node in nodes {
            if node.name.isEmpty || !seen.insert(node.name).inserted { continue }
            let path = prefix.isEmpty ? node.name : prefix + "/" + node.name
            guard RelPath.isSafe(path) else {
                throw ChronicleError.fail("Refusing a path that leaves the folder.")
            }
            rows.append(removedRow(path: path, node: node))
        }
        return rows
    }

    private static func removedRow(path: String, node: TreeNode) -> BrowserRow {
        BrowserRow(
            path: path,
            kind: node.kind == "dir" || node.kind == "link" ? node.kind : "file",
            change: "removed",
            size: node.kind == "dir" ? 0 : (node.size ?? 0),
            newBytes: 0,
            chunkCount: node.chunks?.count ?? 0
        )
    }

    private static func node(from entry: Entry) -> TreeNode {
        let name = leafName(entry.path)
        if entry.kind == "dir" {
            return TreeNode(
                name: name, kind: "dir", mode: entry.mode, mtimeNS: entry.mtimeNS,
                size: nil, chunks: nil, lengths: nil, target: nil, tree: nil
            )
        }
        if entry.kind == "link" {
            return TreeNode(
                name: name, kind: "link", mode: entry.mode, mtimeNS: entry.mtimeNS,
                size: entry.size, chunks: nil, lengths: nil, target: entry.target ?? "", tree: nil
            )
        }
        return TreeNode(
            name: name, kind: "file", mode: entry.mode, mtimeNS: entry.mtimeNS,
            size: entry.size, chunks: entry.chunks, lengths: entry.lengths, target: nil, tree: nil
        )
    }

    /// One directory. An unchanged folder stays, with change "same", and its contents are not read.
    private static func rowsForDirectory(
        vault: URL,
        directory: String,
        nodes: [TreeNode],
        parentNodes: [String: TreeNode],
        comparable: Bool,
        carried: Set<String>,
        unread: [String]
    ) throws -> [BrowserRow] {
        var rows: [BrowserRow] = []
        var names = Set<String>()
        var seen = Set<String>()
        for node in nodes {
            if node.name.isEmpty || !names.insert(node.name).inserted { continue }
            let path = directory.isEmpty ? node.name : directory + "/" + node.name
            guard RelPath.isSafe(path) else {
                throw ChronicleError.fail("Refusing a path that leaves the folder.")
            }
            if !seen.insert(path).inserted { continue }
            let old = comparable ? parentNodes[node.name] : nil
            if node.kind == "dir" {
                let hasFiles: Bool
                if carried.contains(path), let child = node.tree {
                    hasFiles = subtreeHasFile(vault, child)
                } else {
                    hasFiles = true
                }
                let change = directoryChange(
                    path: path, node: node, old: old, comparable: comparable, carried: carried, hasFiles: hasFiles
                ) ?? "same"
                rows.append(BrowserRow(
                    path: path, kind: "dir", change: change, size: 0, newBytes: 0, chunkCount: 0,
                    contents: folderContents(node: node, old: old, comparable: comparable)
                ))
                continue
            }
            rows.append(fileRow(path: path, node: node, old: old, comparable: comparable, carried: carried))
        }
        if comparable {
            for (name, node) in parentNodes where !names.contains(name) {
                let path = directory.isEmpty ? name : directory + "/" + name
                if seen.contains(path) || !RelPath.isSafe(path) { continue }
                seen.insert(path)
                rows.append(removedRow(path: path, node: node))
            }
        }
        for path in unread where parentPath(path) == directory && !seen.contains(path) && RelPath.isSafe(path) {
            seen.insert(path)
            rows.append(BrowserRow(path: path, kind: "file", change: "unread", size: 0, newBytes: 0, chunkCount: 0))
        }
        return rows
    }

    private enum BrowseParent {
        case absent(comparable: Bool)
        case inline
        case tree(String)
    }

    private static func browseParent(_ vault: URL, of stored: StoredSnapshot) throws -> BrowseParent {
        guard let parentID = stored.parent else { return .absent(comparable: true) }
        if let match = try storedParent(vault, parentID) { return match }
        let older = ((try? snapshotIDs(vault)) ?? []).filter { $0 < stored.id }.sorted()
        for id in older.reversed() {
            if let match = try storedParent(vault, id) { return match }
        }
        return .absent(comparable: false)
    }

    private static func storedParent(_ vault: URL, _ id: String) throws -> BrowseParent? {
        guard let stored = try? readStored(vault, id) else { return nil }
        if let files = stored.files, !files.isEmpty { return .inline }
        if let tree = stored.tree, !tree.isEmpty, treeIsReadable(vault, tree) { return .tree(tree) }
        if (stored.files ?? []).isEmpty && (stored.tree ?? "").isEmpty { return .absent(comparable: true) }
        return nil
    }

    private static func browseExpanded(_ vault: URL, _ id: String) throws -> VersionBrowse {
        let snap = try load(vault, id)
        let basis = compared(vault: vault, to: snap)
        let names = Set((try? config(vault).skipNames) ?? VaultConfig.defaultSkip)
        let warnings = snap.warnings(skipNames: names)
        let rows = Diff.rows(
            current: snap.files,
            parent: basis.parent?.files,
            comparable: basis.comparable,
            carried: warnings.carried,
            unread: warnings.unread
        )
        let folders = snap.files.compactMap { $0.kind == "dir" ? $0.path : nil }.sorted()
        return VersionBrowse(rows: rows, folders: folders)
    }

    private static func browseTrees(
        vault: URL,
        current: String,
        parent: String?,
        comparable: Bool,
        skipped: [String]
    ) throws -> VersionBrowse {
        let skip = Set((try? config(vault).skipNames) ?? VaultConfig.defaultSkip)
        var carried = Set<String>()
        var unread: [String] = []
        for path in skipped {
            if RelPath.isExcluded(path, names: skip) { continue }
            if try nodeExists(vault, current, path) {
                carried.insert(path)
            } else {
                unread.append(path)
            }
        }
        var rows: [BrowserRow] = []
        var folders: [String] = []
        var seen = Set<String>()
        _ = try browseDirectory(
            vault: vault,
            current: current,
            parent: comparable ? parent : nil,
            prefix: "",
            comparable: comparable,
            carried: carried,
            chain: [],
            rows: &rows,
            folders: &folders,
            seen: &seen
        )
        for path in unread where seen.insert(path).inserted {
            rows.append(BrowserRow(path: path, kind: "file", change: "unread", size: 0, newBytes: 0, chunkCount: 0))
        }
        rows.sort { $0.path < $1.path }
        folders.sort()
        return VersionBrowse(rows: rows, folders: folders)
    }

    /// One directory against its parent. Returns whether this directory holds a file or link.
    private static func browseDirectory(
        vault: URL,
        current: String,
        parent: String?,
        prefix: String,
        comparable: Bool,
        carried: Set<String>,
        chain: Set<String>,
        rows: inout [BrowserRow],
        folders: inout [String],
        seen: inout Set<String>
    ) throws -> Bool {
        if chain.contains(current) {
            throw ChronicleError.fail("A directory record repeats itself.")
        }
        var chain = chain
        chain.insert(current)
        let nodes = try readNodes(vault, current)
        var parentNodes: [String: TreeNode] = [:]
        if let parent {
            for node in try readNodes(vault, parent) where parentNodes[node.name] == nil {
                parentNodes[node.name] = node
            }
        }
        var hasFiles = false
        var names = Set<String>()
        for node in nodes {
            if !names.insert(node.name).inserted { continue }
            let path = prefix.isEmpty ? node.name : prefix + "/" + node.name
            guard RelPath.isSafe(path) else {
                throw ChronicleError.fail("Refusing a path that leaves the folder.")
            }
            let old = comparable ? parentNodes[node.name] : nil
            if node.kind == "dir" {
                folders.append(path)
                let childHas = try browseDirectory(
                    vault: vault,
                    current: node.tree ?? "",
                    parent: old?.kind == "dir" ? old?.tree : nil,
                    prefix: path,
                    comparable: comparable,
                    carried: carried,
                    chain: chain,
                    rows: &rows,
                    folders: &folders,
                    seen: &seen
                )
                if childHas { hasFiles = true }
                if !seen.insert(path).inserted { continue }
                let change = directoryChange(path: path, node: node, old: old, comparable: comparable, carried: carried, hasFiles: childHas)
                if let change {
                    rows.append(BrowserRow(path: path, kind: "dir", change: change, size: 0, newBytes: 0, chunkCount: 0))
                } else {
                    seen.remove(path)
                }
                continue
            }
            if node.kind == "file" || node.kind == "link" { hasFiles = true }
            if !seen.insert(path).inserted { continue }
            rows.append(fileRow(path: path, node: node, old: old, comparable: comparable, carried: carried))
        }
        if comparable {
            var removed = Set<String>()
            for (name, node) in parentNodes where !names.contains(name) {
                if !removed.insert(name).inserted { continue }
                let path = prefix.isEmpty ? name : prefix + "/" + name
                if seen.contains(path) { continue }
                try appendRemoved(vault: vault, node: node, path: path, chain: chain, rows: &rows, seen: &seen)
            }
        }
        return hasFiles
    }

    /// True when a carried folder holds a file or link somewhere under it.
    /// A record that cannot be read counts as having files, so a mode change is not hidden.
    private static func subtreeHasFile(_ vault: URL, _ root: String) -> Bool {
        var pending: [(String, Set<String>)] = [(root, [])]
        while let next = pending.popLast() {
            if next.1.contains(next.0) { return true }
            guard let nodes = try? readNodes(vault, next.0) else { return true }
            var chain = next.1
            chain.insert(next.0)
            for node in nodes {
                if node.kind == "file" || node.kind == "link" { return true }
                if node.kind == "dir", let child = node.tree {
                    pending.append((child, chain))
                }
            }
        }
        return false
    }

    private static func directoryChange(
        path: String,
        node: TreeNode,
        old: TreeNode?,
        comparable: Bool,
        carried: Set<String>,
        hasFiles: Bool
    ) -> String? {
        if carried.contains(path) && !hasFiles { return "carried" }
        if !comparable { return nil }
        guard let old else { return "added" }
        if old.kind != "dir" || old.mode != node.mode { return "changed" }
        return nil
    }

    /// The folder entry can be unchanged while a file inside it is not.
    /// The saved listing's id changes when any of those contents change, and reading that listing is not required.
    private static func folderContents(node: TreeNode, old: TreeNode?, comparable: Bool) -> String {
        guard comparable, let old, old.kind == "dir",
              let oldTree = old.tree, let newTree = node.tree,
              !oldTree.isEmpty, !newTree.isEmpty, oldTree != newTree else { return "" }
        return "changed"
    }

    private static func fileRow(
        path: String,
        node: TreeNode,
        old: TreeNode?,
        comparable: Bool,
        carried: Set<String>
    ) -> BrowserRow {
        let chunks = node.chunks ?? []
        let lengths = node.lengths ?? []
        var change = "same"
        if carried.contains(path) || hasCarriedAncestor(path, carried) {
            change = "carried"
        } else if comparable {
            if old == nil {
                change = "added"
            } else if old?.kind != node.kind || (old?.chunks ?? []) != chunks || (old?.target ?? "") != (node.target ?? "") || (old?.size ?? 0) != (node.size ?? 0) || old?.mode != node.mode {
                change = "changed"
            }
        }
        var fresh: Int64 = 0
        if comparable {
            if let old {
                let have = Set(old.chunks ?? [])
                for (hash, length) in zip(chunks, lengths) where !have.contains(hash) {
                    fresh += Int64(length)
                }
            } else {
                fresh = lengths.reduce(Int64(0)) { $0 + Int64($1) }
            }
        }
        return BrowserRow(
            path: path,
            kind: node.kind,
            change: change,
            size: node.size ?? 0,
            newBytes: fresh,
            chunkCount: chunks.count
        )
    }

    private static func hasCarriedAncestor(_ path: String, _ carried: Set<String>) -> Bool {
        var path = path
        while let slash = path.lastIndex(of: "/") {
            path = String(path[..<slash])
            if carried.contains(path) { return true }
        }
        return false
    }

    private static func appendRemoved(
        vault: URL,
        node: TreeNode,
        path: String,
        chain: Set<String>,
        rows: inout [BrowserRow],
        seen: inout Set<String>
    ) throws {
        var pending: [(TreeNode, String, Set<String>)] = [(node, path, chain)]
        while let next = pending.popLast() {
            if !seen.insert(next.1).inserted { continue }
            let item = next.0
            rows.append(BrowserRow(
                path: next.1,
                kind: item.kind,
                change: "removed",
                size: item.kind == "dir" ? 0 : (item.size ?? 0),
                newBytes: 0,
                chunkCount: item.chunks?.count ?? 0
            ))
            guard item.kind == "dir", let hash = item.tree else { continue }
            if next.2.contains(hash) {
                throw ChronicleError.fail("A directory record repeats itself.")
            }
            var chain = next.2
            chain.insert(hash)
            for child in try readNodes(vault, hash) {
                let childPath = next.1.isEmpty ? child.name : next.1 + "/" + child.name
                pending.append((child, childPath, chain))
            }
        }
    }

    /// Walks the source one directory at a time and writes that directory's record before forgetting it.
    private final class FolderWalker {
        let vault: URL
        let vaultPath: String
        let skip: Set<String>
        let history: PriorHistory
        let verify: Bool
        let store: ChunkStore?
        let trees: TreeStore?
        let params: ChunkParams
        let progress: ((String) -> Void)?
        let isCancelled: (() -> Bool)?
        var stats = SnapshotStats()
        var ledger = SkipLedger()
        let accum = ChunkAccum()

        struct Prior {
            var kind: String
            var mode: UInt32
            var mtimeNS: Int64
            var size: Int64
            var chunks: [String]
            var lengths: [Int]
            var target: String?
            var tree: String?

            static func from(node: TreeNode) -> Prior {
                Prior(
                    kind: node.kind, mode: node.mode, mtimeNS: node.mtimeNS, size: node.size ?? 0,
                    chunks: node.chunks ?? [], lengths: node.lengths ?? [], target: node.target, tree: node.tree
                )
            }

            static func from(entry: Entry) -> Prior {
                Prior(
                    kind: entry.kind, mode: entry.mode, mtimeNS: entry.mtimeNS, size: entry.size,
                    chunks: entry.chunks, lengths: entry.lengths, target: entry.target, tree: nil
                )
            }
        }

        final class DirBuild {
            var nodes: [TreeNode] = []
            var names = Set<String>()
        }

        struct SkipLedger {
            private(set) var warnings: [String] = []
            private(set) var routines: [String] = []
            private(set) var total = 0
            private var exact = Set<String>()
            private var covered = Set<String>()

            mutating func add(_ path: String, routine: Bool) {
                total += 1
                if routine {
                    if routines.count < 200 { routines.append(path) }
                } else if warnings.count < 200 {
                    warnings.append(path)
                }
            }

            mutating func noteExact(_ path: String) {
                if warnings.contains(path) {
                    exact.insert(path)
                    covered.insert(path)
                }
            }

            mutating func noteCovered(_ path: String) {
                if warnings.contains(path) { covered.insert(path) }
            }

            func storedList() -> [String] {
                var list = warnings
                if list.count < 200 {
                    list.append(contentsOf: routines.prefix(200 - list.count))
                }
                return list
            }

            func access() -> (carried: Set<String>, unread: Set<String>) {
                var carried = Set<String>()
                var unread = Set<String>()
                for path in warnings {
                    if exact.contains(path) {
                        carried.insert(path)
                    } else if !covered.contains(path) {
                        unread.insert(path)
                    }
                }
                return (carried, unread)
            }
        }

        static func scan(
            source: URL,
            vault: URL,
            skip: Set<String>,
            parent: PriorHistory,
            verify: Bool,
            store: ChunkStore?,
            trees: TreeStore?,
            params: ChunkParams,
            progress: ((String) -> Void)?,
            isCancelled: (() -> Bool)?
        ) throws -> FolderScan {
            let walker = FolderWalker(
                vault: vault,
                vaultPath: vault.resolvingSymlinksInPath().path,
                skip: skip,
                history: parent,
                verify: verify,
                store: store,
                trees: trees,
                params: params,
                progress: progress,
                isCancelled: isCancelled
            )
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: source.path).sorted()
            } catch {
                throw ChronicleError.fail("Could not read \(source.path).")
            }
            let rootHash: String?
            if case .tree(_, let root, _) = parent { rootHash = root } else { rootHash = nil }
            let tree = try walker.walk(relative: "", absolute: source.path, names: names, parentHash: rootHash)
            let access = walker.ledger.access()
            walker.stats.skippedCount = walker.ledger.total
            return FolderScan(
                rootTree: tree,
                skipped: walker.ledger.storedList(),
                stats: walker.stats,
                carried: access.carried,
                unread: access.unread
            )
        }

        init(
            vault: URL,
            vaultPath: String,
            skip: Set<String>,
            history: PriorHistory,
            verify: Bool,
            store: ChunkStore?,
            trees: TreeStore?,
            params: ChunkParams,
            progress: ((String) -> Void)?,
            isCancelled: (() -> Bool)?
        ) {
            self.vault = vault
            self.vaultPath = vaultPath
            self.skip = skip
            self.history = history
            self.verify = verify
            self.store = store
            self.trees = trees
            self.params = params
            self.progress = progress
            self.isCancelled = isCancelled
        }

        func walk(relative: String, absolute: String, names: [String], parentHash: String?) throws -> String {
            let prior = try loadPrior(relative: relative, parentHash: parentHash)
            let build = DirBuild()
            for name in names {
                try autoreleasepool {
                    try self.consume(
                        name: name,
                        parentRelative: relative,
                        parentAbsolute: absolute,
                        prior: prior,
                        build: build
                    )
                }
            }
            for (name, old) in prior where !build.names.contains(name) {
                stats.removedFiles += 1
                let path = join(relative, name)
                if old.kind == "dir" {
                    stats.removedFiles += try descendantCount(old, path)
                }
            }
            return try commit(build.nodes)
        }

        func consume(
            name: String,
            parentRelative: String,
            parentAbsolute: String,
            prior: [String: Prior],
            build: DirBuild
        ) throws {
            let relative = join(parentRelative, name)
            let absolute = parentAbsolute == "/" ? "/" + name : parentAbsolute + "/" + name
            let old = prior[name]
            try Vault.stopIfCancelled(isCancelled)
            guard let info = Vault.lstatInfo(absolute) else {
                if let old, !RelPath.isExcluded(relative, names: skip) {
                    try adopt(name: name, relative: relative, prior: old, build: build)
                } else {
                    noteSkip(relative, stored: false, covered: false)
                }
                return
            }
            if leavesOut(name, parent: parentRelative) || absolute == vaultPath || absolute.hasPrefix(vaultPath + "/") {
                noteSkip(relative, stored: false, covered: false)
                return
            }
            progress?(relative)
            try Vault.stopIfCancelled(isCancelled)
            switch info.kind {
            case "dir":
                let listed: [String]
                do {
                    listed = try FileManager.default.contentsOfDirectory(atPath: absolute).sorted()
                } catch {
                    try seal(name: name, relative: relative, info: info, prior: old, build: build)
                    return
                }
                let childHash = old?.kind == "dir" ? old?.tree : nil
                let tree = try walk(relative: relative, absolute: absolute, names: listed, parentHash: childHash)
                appendDir(name: name, info: info, tree: tree, build: build)
                stats.dirCount += 1
                classify(kind: "dir", mode: info.mode, size: 0, chunks: [], target: nil, prior: old)
                build.names.insert(name)
            case "link":
                let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: absolute)) ?? ""
                appendLink(name: name, info: info, target: target, build: build)
                stats.linkCount += 1
                classify(kind: "link", mode: info.mode, size: info.size, chunks: [], target: target, prior: old)
                build.names.insert(name)
            case "file":
                try takeFile(name: name, relative: relative, absolute: absolute, info: info, prior: old, build: build)
            default:
                if let old {
                    try adopt(name: name, relative: relative, prior: old, build: build)
                } else {
                    noteSkip(relative, stored: false, covered: false)
                }
            }
        }

        func takeFile(
            name: String,
            relative: String,
            absolute: String,
            info: StatInfo,
            prior: Prior?,
            build: DirBuild
        ) throws {
            if !verify,
               let prior,
               prior.kind == "file",
               prior.size == info.size,
               prior.mtimeNS == info.mtimeNS {
                appendFile(name: name, mode: info.mode, mtime: prior.mtimeNS, size: prior.size, chunks: prior.chunks, lengths: prior.lengths, build: build)
                stats.fileCount += 1
                stats.logicalBytes += info.size
                stats.reusedChunkBytes += info.size
                if prior.mode != info.mode { stats.changedFiles += 1 } else { stats.unchangedFiles += 1 }
                build.names.insert(name)
                return
            }
            if !Vault.canRead(absolute) {
                if let prior {
                    try adopt(name: name, relative: relative, prior: prior, build: build)
                } else {
                    noteSkip(relative, stored: false, covered: false)
                }
                return
            }
            guard let store else {
                stats.fileCount += 1
                stats.logicalBytes += info.size
                if prior == nil { stats.addedFiles += 1 } else { stats.changedFiles += 1 }
                build.names.insert(name)
                return
            }
            accum.reset()
            do {
                try Vault.ingest(absolute, params: params, store: store, accum: accum, isCancelled: isCancelled)
            } catch let error as ChronicleError {
                throw error
            } catch {
                if let prior {
                    try adopt(name: name, relative: relative, prior: prior, build: build)
                } else {
                    noteSkip(relative, stored: false, covered: false)
                }
                return
            }
            let readSize = accum.lengths.reduce(0, +)
            var mtime = info.mtimeNS
            let size = Int64(readSize)
            if let after = Vault.lstatInfo(absolute), after.kind == "file" {
                if after.size != Int64(readSize) || after.mtimeNS != info.mtimeNS {
                    mtime = 0
                }
            }
            let chunks = accum.chunks
            let lengths = accum.lengths
            appendFile(name: name, mode: info.mode, mtime: mtime, size: size, chunks: chunks, lengths: lengths, build: build)
            stats.fileCount += 1
            stats.logicalBytes += size
            stats.newChunkBytes += accum.newBytes
            stats.reusedChunkBytes += accum.reusedBytes
            classify(kind: "file", mode: info.mode, size: size, chunks: chunks, target: nil, prior: prior)
            build.names.insert(name)
            try Vault.stopIfCancelled(isCancelled)
        }

        /// The folder could not be listed. A directory already stored keeps its record.
        /// A file or link keeps its previous record. A new folder is unread, not an empty one.
        func seal(name: String, relative: String, info: StatInfo, prior: Prior?, build: DirBuild) throws {
            if let prior, prior.kind == "dir" {
                let child = try reusedHash(prior, relative)
                try countCarried(prior, relative)
                appendDir(name: name, info: info, tree: child, build: build)
                stats.dirCount += 1
                classify(kind: "dir", mode: info.mode, size: 0, chunks: [], target: nil, prior: prior)
                build.names.insert(name)
                noteSkip(relative, stored: true, covered: false)
                return
            }
            if let prior {
                try adopt(name: name, relative: relative, prior: prior, build: build)
                return
            }
            noteSkip(relative, stored: false, covered: false)
        }

        /// A path that could not be read keeps the previous record when there is one.
        func adopt(name: String, relative: String, prior: Prior, build: DirBuild) throws {
            switch prior.kind {
            case "file":
                appendFile(name: name, mode: prior.mode, mtime: prior.mtimeNS, size: prior.size, chunks: prior.chunks, lengths: prior.lengths, build: build)
                stats.fileCount += 1
                stats.logicalBytes += prior.size
                stats.reusedChunkBytes += prior.size
                stats.carriedFiles += 1
            case "link":
                appendLink(name: name, info: StatInfo(kind: "link", mode: prior.mode, mtimeNS: prior.mtimeNS, size: prior.size), target: prior.target ?? "", build: build)
                stats.linkCount += 1
                stats.carriedFiles += 1
            case "dir":
                let tree = try reusedHash(prior, relative)
                appendDir(
                    name: name,
                    info: StatInfo(kind: "dir", mode: prior.mode, mtimeNS: prior.mtimeNS, size: 0),
                    tree: tree,
                    build: build
                )
                stats.dirCount += 1
                try countCarried(prior, relative)
            default:
                noteSkip(relative, stored: false, covered: false)
                return
            }
            build.names.insert(name)
            noteSkip(relative, stored: true, covered: false)
        }

        func reusedHash(_ prior: Prior, _ relative: String) throws -> String {
            if let hash = prior.tree, !hash.isEmpty { return hash }
            guard let trees else { return "" }
            if case .inline(_, let files, _, _) = history {
                return try Vault.writeTrees(files, store: trees, root: relative)
            }
            return try emptyHash()
        }

        func emptyHash() throws -> String {
            guard let trees else { return "" }
            let data = try JSONFile.encoder(pretty: false).encode([TreeNode]())
            return try trees.put(data).hash
        }

        func countCarried(_ prior: Prior, _ relative: String) throws {
            if let hash = prior.tree, !hash.isEmpty {
                try visit(hash) { node in
                    switch node.kind {
                    case "file":
                        self.stats.fileCount += 1
                        self.stats.logicalBytes += node.size ?? 0
                        self.stats.reusedChunkBytes += node.size ?? 0
                        self.stats.carriedFiles += 1
                    case "link":
                        self.stats.linkCount += 1
                        self.stats.carriedFiles += 1
                    case "dir":
                        self.stats.dirCount += 1
                    default:
                        break
                    }
                }
                return
            }
            guard case .inline(_, let files, _, _) = history else { return }
            var seen = Set<String>()
            for entry in files where entry.path.hasPrefix(relative + "/") {
                if !seen.insert(entry.path).inserted { continue }
                switch entry.kind {
                case "file":
                    stats.fileCount += 1
                    stats.logicalBytes += entry.size
                    stats.reusedChunkBytes += entry.size
                    stats.carriedFiles += 1
                case "link":
                    stats.linkCount += 1
                    stats.carriedFiles += 1
                case "dir":
                    stats.dirCount += 1
                default:
                    break
                }
            }
        }

        func descendantCount(_ prior: Prior, _ relative: String) throws -> Int {
            if let hash = prior.tree, !hash.isEmpty {
                var count = 0
                try visit(hash) { _ in count += 1 }
                return count
            }
            guard case .inline(_, let files, _, _) = history else { return 0 }
            var seen = Set<String>()
            for entry in files where entry.path.hasPrefix(relative + "/") {
                if entry.kind == "file" || entry.kind == "link" || entry.kind == "dir" {
                    if seen.insert(entry.path).inserted { }
                }
            }
            return seen.count
        }

        func visit(_ hash: String, _ body: (TreeNode) throws -> Void) throws {
            var pending: [(String, Set<String>)] = [(hash, [])]
            while let next = pending.popLast() {
                if next.1.contains(next.0) {
                    throw ChronicleError.fail("A directory record repeats itself.")
                }
                let nodes = try Vault.readNodes(vault, next.0)
                var chain = next.1
                chain.insert(next.0)
                for node in nodes {
                    try body(node)
                    if node.kind == "dir", let child = node.tree {
                        pending.append((child, chain))
                    }
                }
            }
        }

        func classify(kind: String, mode: UInt32, size: Int64, chunks: [String], target: String?, prior: Prior?) {
            guard let prior else {
                stats.addedFiles += 1
                return
            }
            let changed: Bool
            switch kind {
            case "dir":
                changed = prior.kind != "dir" || prior.mode != mode
            case "link":
                changed = prior.kind != "link" || (prior.target ?? "") != (target ?? "") || prior.size != size || prior.mode != mode
            default:
                changed = prior.kind != "file" || prior.chunks != chunks || prior.size != size || prior.mode != mode || prior.target != nil
            }
            if changed { stats.changedFiles += 1 } else { stats.unchangedFiles += 1 }
        }

        func noteSkip(_ path: String, stored: Bool, covered: Bool) {
            let routine = RelPath.isExcluded(path, names: skip) || RelPath.isRestoreLeftover(path)
            ledger.add(path, routine: routine)
            if stored {
                ledger.noteExact(path)
            } else if covered {
                ledger.noteCovered(path)
            } else if !routine {
                stats.unreadFiles += 1
            }
        }

        func appendFile(name: String, mode: UInt32, mtime: Int64, size: Int64, chunks: [String], lengths: [Int], build: DirBuild) {
            guard trees != nil else { return }
            build.nodes.append(TreeNode(
                name: name, kind: "file", mode: mode, mtimeNS: mtime,
                size: size, chunks: chunks, lengths: lengths, target: nil, tree: nil
            ))
        }

        func appendLink(name: String, info: StatInfo, target: String, build: DirBuild) {
            guard trees != nil else { return }
            build.nodes.append(TreeNode(
                name: name, kind: "link", mode: info.mode, mtimeNS: info.mtimeNS,
                size: info.size, chunks: nil, lengths: nil, target: target, tree: nil
            ))
        }

        func appendDir(name: String, info: StatInfo, tree: String, build: DirBuild) {
            guard trees != nil else { return }
            build.nodes.append(TreeNode(
                name: name, kind: "dir", mode: info.mode, mtimeNS: info.mtimeNS,
                size: nil, chunks: nil, lengths: nil, target: nil, tree: tree
            ))
        }

        func commit(_ nodes: [TreeNode]) throws -> String {
            guard let trees else { return "" }
            let data = try JSONFile.encoder(pretty: false).encode(nodes)
            return try trees.put(data).hash
        }

        func loadPrior(relative: String, parentHash: String?) throws -> [String: Prior] {
            switch history {
            case .none, .blank:
                return [:]
            case .inline(_, _, let kids, _):
                var map: [String: Prior] = [:]
                for (name, entry) in kids[relative] ?? [:] where map[name] == nil {
                    map[name] = Prior.from(entry: entry)
                }
                return map
            case .tree:
                guard let parentHash else { return [:] }
                var map: [String: Prior] = [:]
                for node in try Vault.readNodes(vault, parentHash) where map[node.name] == nil {
                    map[node.name] = Prior.from(node: node)
                }
                return map
            }
        }

        func join(_ parent: String, _ name: String) -> String {
            parent.isEmpty ? name : parent + "/" + name
        }

        /// A checked name is that top-level folder or file. A usual name is left out at any depth.
        /// A restore that did not finish is left out wherever it sits, so the next snapshot does not store it.
        func leavesOut(_ name: String, parent: String) -> Bool {
            if name.hasPrefix(".chronicle-restore-") { return true }
            guard skip.contains(name) else { return false }
            if parent.isEmpty { return true }
            return VaultConfig.defaultSkip.contains(name)
        }
    }


    /// Writes `skipNames` and the chunk size before the first snapshot.
    /// An existing history keeps the list and the chunk size it already has.
    static func prepare(vault: URL, source: URL, name: String, skipNames: [String], chunk: ChunkParams = .standard) throws {
        if !SnapshotPlace.isReachable(vault.path) {
            throw ChronicleError.fail("Snapshots are unavailable. Plug the drive back in.")
        }
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let sourceURL = URL(fileURLWithPath: source.resolvingSymlinksInPath().path, isDirectory: true)
        _ = try ensureConfig(
            vault: vault,
            source: sourceURL,
            name: name,
            skipNames: FolderSetup.sanitize(skipNames),
            chunk: chunk
        )
    }

    private static func ensureConfig(
        vault: URL,
        source: URL,
        name: String,
        skipNames: [String] = VaultConfig.defaultSkip,
        chunk: ChunkParams = .standard
    ) throws -> VaultConfig {
        try FileManager.default.createDirectory(at: vault.appendingPathComponent("chunks"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vault.appendingPathComponent("snapshots"), withIntermediateDirectories: true)
        let configURL = vault.appendingPathComponent("vault.json")
        if FileManager.default.fileExists(atPath: configURL.path) {
            let config = try JSONFile.read(VaultConfig.self, from: configURL)
            guard config.format == AppInfo.format else {
                throw ChronicleError.fail("This history is \(config.format). Chronicle reads \(AppInfo.format).")
            }
            return config
        }
        try chunk.validate()
        let config = VaultConfig(
            format: AppInfo.format,
            id: UUID().uuidString,
            name: name,
            source: source.path,
            created: TimeText.nowISO(),
            chunk: chunk,
            skipNames: skipNames
        )
        try AppInfo.format.appending("\n").write(to: vault.appendingPathComponent("FORMAT"), atomically: true, encoding: .utf8)
        try JSONFile.write(config, to: configURL, pretty: true)
        return config
    }

    private static func ingest(
        _ path: String,
        params: ChunkParams,
        store: ChunkStore,
        accum: ChunkAccum,
        isCancelled: (() -> Bool)?
    ) throws {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        let splitter = ChunkSplitter(params: params)
        splitter.onChunk = { data in
            try stopIfCancelled(isCancelled)
            let (hash, isNew) = try store.put(data)
            accum.chunks.append(hash)
            accum.lengths.append(data.count)
            if isNew { accum.newBytes += Int64(data.count) }
            else { accum.reusedBytes += Int64(data.count) }
        }
        while true {
            try stopIfCancelled(isCancelled)
            let piece = try handle.read(upToCount: 256 * 1024) ?? Data()
            if piece.isEmpty { break }
            try splitter.feed(piece)
        }
        try splitter.finish()
    }

    private static func stopIfCancelled(_ isCancelled: (() -> Bool)?) throws {
        if isCancelled?() == true {
            throw ChronicleError.snapshotCancelled
        }
    }

    private static func guardDestination(_ dest: URL, source: String, vault: URL, allowInsideSource: Bool) throws {
        let destPath = PathGuard.canonicalDestination(dest.path)
        let sourcePath = PathGuard.canonicalDestination(source)
        let vaultPath = PathGuard.canonicalDestination(vault.path)
        if !allowInsideSource && PathGuard.isInside(destPath, of: sourcePath) {
            throw ChronicleError.fail("Chronicle will not write into the watched folder. Choose another place.")
        }
        if PathGuard.isInside(destPath, of: vaultPath) {
            throw ChronicleError.fail("Choose a destination outside the history.")
        }
    }

    private static func destinationURL(_ root: URL, _ relative: String) throws -> URL {
        guard RelPath.isSafe(relative) else {
            throw ChronicleError.fail("Refusing a path that leaves the folder.")
        }
        let url = root.appendingPathComponent(relative)
        let rootPath = root.standardizedFileURL.path
        let full = url.standardizedFileURL.path
        if full != rootPath && !full.hasPrefix(rootPath + "/") {
            throw ChronicleError.fail("Refusing a path that leaves the folder.")
        }
        return url
    }

    /// Creates missing parent folders for Put Back. A file or a symlink in the way is left as it is.
    private static func preparePutBackParents(_ dir: URL, root: URL) throws {
        let rootPath = root.standardizedFileURL.path
        let dirPath = dir.standardizedFileURL.path
        guard dirPath == rootPath || dirPath.hasPrefix(rootPath + "/") else {
            throw ChronicleError.fail("Refusing to write outside the destination.")
        }
        if dirPath == rootPath { return }
        let relative = String(dirPath.dropFirst(rootPath.count + 1))
        var built = rootPath
        for part in relative.split(separator: "/") {
            built += "/" + part
            var info = stat()
            if lstat(built, &info) == 0 {
                if info.st_mode & S_IFMT == S_IFLNK {
                    throw ChronicleError.fail("Refusing to follow a symlink in the destination.")
                }
                if info.st_mode & S_IFMT != S_IFDIR {
                    throw ChronicleError.fail("A file is where a folder should be.")
                }
            } else {
                try FileManager.default.createDirectory(atPath: built, withIntermediateDirectories: false)
            }
        }
    }

    private static func prepareDirectory(_ dir: URL, root: URL) throws {
        let rootPath = root.standardizedFileURL.path
        let dirPath = dir.standardizedFileURL.path
        guard dirPath == rootPath || dirPath.hasPrefix(rootPath + "/") else {
            throw ChronicleError.fail("Refusing to write outside the destination.")
        }
        if dirPath == rootPath {
            if let kind = lstatInfo(rootPath)?.kind {
                if kind == "link" {
                    throw ChronicleError.fail("Refusing to follow a symlink in the destination.")
                }
                if kind != "dir" {
                    throw ChronicleError.fail("A file is where a folder should be.")
                }
                return
            }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            return
        }
        let relative = String(dirPath.dropFirst(rootPath.count + 1))
        var built = rootPath
        for part in relative.split(separator: "/") {
            built += "/" + part
            var info = stat()
            if lstat(built, &info) == 0 {
                if info.st_mode & S_IFMT == S_IFLNK {
                    throw ChronicleError.fail("Refusing to follow a symlink in the destination.")
                }
                if info.st_mode & S_IFMT != S_IFDIR {
                    throw ChronicleError.fail("A file is where a folder should be.")
                }
            } else {
                try FileManager.default.createDirectory(atPath: built, withIntermediateDirectories: false)
            }
        }
    }

    private static func streamFile(_ entry: Entry, store: ChunkStore, to handle: FileHandle,
                                   progress: Progress? = nil, maxBytes: Int64? = nil) throws {
        guard entry.chunks.count == entry.lengths.count else {
            throw ChronicleError.fail("\(entry.path) has a broken chunk list.")
        }
        // A text preview stops early. Restore passes no cap and still requires the recorded size.
        let goal = min(entry.size, maxBytes ?? entry.size)
        var written: Int64 = 0
        progress?.totalUnitCount = max(Int64(1), goal)
        var lastMark = Date.distantPast
        for (hash, length) in zip(entry.chunks, entry.lengths) {
            if progress?.isCancelled == true { throw CancellationError() }
            // Only a capped preview stops early. Restore reads every chunk and checks the recorded size.
            if maxBytes != nil && written >= goal { break }
            try autoreleasepool {
                let data = try store.read(hash)
                if data.count != length {
                    throw ChronicleError.fail("\(entry.path) changed size inside a chunk.")
                }
                let count = Int64(data.count)
                // Stop before this chunk would write past the recorded size. The subtraction
                // is safe: a written total already past the size fails the first comparison.
                if written > entry.size || count > entry.size - written {
                    throw ChronicleError.fail("\(entry.path) did not restore to its recorded size.")
                }
                let room = goal - written
                if count > room {
                    try handle.write(contentsOf: data.prefix(Int(room)))
                    written += room
                } else {
                    try handle.write(contentsOf: data)
                    written += count
                }
            }
            guard let progress else { continue }
            let now = Date()
            if written >= goal || now.timeIntervalSince(lastMark) >= 0.1 {
                lastMark = now
                progress.completedUnitCount = written
            }
        }
        guard written == goal else {
            throw ChronicleError.fail("\(entry.path) did not restore to its recorded size.")
        }
    }

    private static func writeFile(_ url: URL, entry: Entry, store: ChunkStore) throws {
        try refuseFolder(at: url)
        // The original stays until every chunk has been read and the copy is complete.
        let partial = temporaryRestore(url)
        var published = false
        defer {
            if !published { try? FileManager.default.removeItem(at: partial) }
        }
        FileManager.default.createFile(atPath: partial.path, contents: nil)
        let handle = try FileHandle(forWritingTo: partial)
        do {
            try streamFile(entry, store: store, to: handle)
            // The bytes are durable before the original name is replaced. Sync while
            // the copy is still open: a mode of 000 cannot be opened again.
            let fd = handle.fileDescriptor
            if fsync(fd) != 0 {
                throw ChronicleError.fail("\(entry.path) could not be put in place (\(String(cString: strerror(errno)))).")
            }
            if fcntl(fd, F_FULLFSYNC) != 0 {
                throw ChronicleError.fail("\(entry.path) could not be put in place (\(String(cString: strerror(errno)))).")
            }
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        chmod(partial.path, mode_t(entry.mode))
        try commitRestore(partial, replacing: url, name: entry.path)
        published = true
    }

    private static func writeLink(_ url: URL, target: String, name: String) throws {
        try refuseFolder(at: url)
        let partial = temporaryRestore(url)
        var published = false
        defer {
            if !published { try? FileManager.default.removeItem(at: partial) }
        }
        try FileManager.default.createSymbolicLink(atPath: partial.path, withDestinationPath: target)
        try commitRestore(partial, replacing: url, name: name)
        published = true
    }

    /// A sibling of the destination, so the final rename stays on the same drive.
    /// A leftover with this prefix is left out of the next snapshot.
    private static func temporaryRestore(_ url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".chronicle-restore-\(UUID().uuidString)")
    }

    /// A folder is never moved aside to make room for a file. Its contents stay.
    private static func refuseFolder(at dest: URL) throws {
        if lstatInfo(dest.path)?.kind == "dir" {
            throw ChronicleError.fail("A folder is where that file should be.")
        }
    }

    /// Puts a finished copy in place. A file or link already there is replaced by the rename.
    /// A directory is left as it is.
    private static func commitRestore(_ partial: URL, replacing dest: URL, name: String) throws {
        try refuseFolder(at: dest)
        try renameItem(partial, to: dest, name: name)
    }

    private static func renameItem(_ source: URL, to dest: URL, name: String) throws {
        var reason = ""
        let renamed = source.path.withCString { src in
            dest.path.withCString { dst in
                if rename(src, dst) == 0 { return true }
                reason = String(cString: strerror(errno))
                return false
            }
        }
        if !renamed {
            throw ChronicleError.fail("\(name) could not be put in place (\(reason)).")
        }
    }

    private static func applyMtime(_ path: String, _ mtimeNS: Int64) {
        var seconds = mtimeNS / 1_000_000_000
        var nanos = mtimeNS % 1_000_000_000
        if nanos < 0 {
            seconds -= 1
            nanos += 1_000_000_000
        }
        let when = timespec(tv_sec: time_t(seconds), tv_nsec: Int(nanos))
        var times = [when, when]
        _ = path.withCString { utimensat(AT_FDCWD, $0, &times, AT_SYMLINK_NOFOLLOW) }
    }

    private static func lstatInfo(_ path: String) -> StatInfo? {
        var info = stat()
        if lstat(path, &info) != 0 { return nil }
        let kind: String
        switch info.st_mode & S_IFMT {
        case S_IFREG: kind = "file"
        case S_IFDIR: kind = "dir"
        case S_IFLNK: kind = "link"
        default: kind = "other"
        }
        let mtime = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        return StatInfo(kind: kind, mode: UInt32(info.st_mode & 0o777), mtimeNS: mtime, size: Int64(info.st_size))
    }

    private static func isDirectory(_ path: String) -> Bool {
        lstatInfo(path)?.kind == "dir" || {
            var info = stat()
            return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
        }()
    }

    private static func relativePath(_ path: String, _ root: String) -> String {
        if let stripped = strip(path, root) { return stripped }
        // The enumerator reports /private/var while the root may be /var.
        // Resolve the parent only, so a symlink keeps its own name.
        let resolvedRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL.path
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        let name = URL(fileURLWithPath: path).lastPathComponent
        if parent == resolvedRoot { return name }
        if let under = strip(parent, resolvedRoot), !under.isEmpty {
            return under + "/" + name
        }
        return ""
    }

    private static func strip(_ path: String, _ root: String) -> String? {
        if path == root { return "" }
        if path.hasPrefix(root + "/") { return String(path.dropFirst(root.count + 1)) }
        return nil
    }

    /// Logical size of regular files under `url`. Directories are not added, and a symlink is
    /// not followed. The walk stops between each directory and each batch while a folder is open.
    /// A volume that cannot list this way is counted with FileManager instead.
    private static func directoryBytes(_ url: URL) -> Int64 {
        pauseForFolderRead()
        if let counted = bulkDirectoryBytes(url.path) {
            return counted
        }
        return enumeratedDirectoryBytes(url)
    }

    private enum BulkDirectory {
        case absent
        case unsupported
        case counted(Int64, [String])
    }

    /// Nil means the root could not be listed this way. The caller uses FileManager.
    private static func bulkDirectoryBytes(_ root: String) -> Int64? {
        var total: Int64 = 0
        var pending = [root]
        while let path = pending.popLast() {
            pauseForFolderRead()
            switch bulkScan(path) {
            case .absent:
                continue
            case .unsupported:
                if path == root { return nil }
                total += enumeratedDirectoryBytes(URL(fileURLWithPath: path))
            case .counted(let bytes, let children):
                total += bytes
                pending.append(contentsOf: children)
            }
        }
        return total
    }

    private static func bulkScan(_ path: String) -> BulkDirectory {
        let fd = open(path, O_RDONLY | O_DIRECTORY)
        if fd < 0 { return .absent }
        defer { close(fd) }
        var list = attrlist(
            bitmapcount: u_short(ATTR_BIT_MAP_COUNT),
            reserved: 0,
            commonattr: attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
                | attrgroup_t(ATTR_CMN_NAME)
                | attrgroup_t(ATTR_CMN_OBJTYPE)
                | attrgroup_t(ATTR_CMN_ERROR),
            volattr: 0,
            dirattr: 0,
            fileattr: attrgroup_t(ATTR_FILE_DATALENGTH),
            forkattr: 0
        )
        let capacity = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: capacity)
        var total: Int64 = 0
        var children: [String] = []
        while true {
            pauseForFolderRead()
            let count = buffer.withUnsafeMutableBytes { raw -> Int32 in
                guard let base = raw.baseAddress else { return -1 }
                return getattrlistbulk(fd, &list, base, capacity, 0)
            }
            if count < 0 { return .unsupported }
            if count == 0 { break }
            var offset = 0
            for _ in 0..<count {
                guard offset + 4 <= buffer.count else { break }
                let length = Int(buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) })
                guard length >= 4, offset + length <= buffer.count else { break }
                if let item = bulkItem(buffer, start: offset, length: length) {
                    // VREG is 1. VDIR is 2. Anything else, including a symlink, is skipped.
                    if item.type == 2 {
                        children.append(path + "/" + item.name)
                    } else if item.type == 1 {
                        total += item.size
                    }
                }
                offset += length
            }
        }
        return .counted(total, children)
    }

    /// One `getattrlistbulk` record. The data-fork length is 4-byte aligned here, not 8.
    private static func bulkItem(_ buffer: [UInt8], start: Int, length: Int) -> (name: String, type: UInt32, size: Int64)? {
        var cursor = start + 4
        func read<T>(_ type: T.Type) -> T? {
            let size = MemoryLayout<T>.size
            let aligned = (cursor + 3) & ~3
            guard aligned + size <= start + length else { return nil }
            cursor = aligned + size
            return buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: aligned, as: T.self) }
        }
        guard let returned = read(attribute_set_t.self) else { return nil }
        var name = ""
        if returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 {
            guard let ref = read(attrreference_t.self) else { return nil }
            let refPos = cursor - MemoryLayout<attrreference_t>.size
            let nameAt = refPos + Int(ref.attr_dataoffset)
            let nameLen = Int(ref.attr_length)
            guard nameLen > 1, nameAt >= start, nameAt + nameLen <= start + length else { return nil }
            name = String(decoding: buffer[nameAt..<(nameAt + nameLen - 1)], as: UTF8.self)
        }
        var type: UInt32 = 0
        if returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
            guard let value = read(UInt32.self) else { return nil }
            type = value
        }
        if returned.commonattr & attrgroup_t(ATTR_CMN_ERROR) != 0 {
            guard read(UInt32.self) != nil else { return nil }
        }
        var size: Int64 = 0
        if returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH) != 0 {
            guard let value = read(Int64.self) else { return nil }
            size = value
        }
        if name.isEmpty || name == "." || name == ".." { return nil }
        return (name, type, size)
    }

    private static func enumeratedDirectoryBytes(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: []
        ) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            pauseForFolderRead()
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values?.isRegularFile == true {
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return total
    }

    private static func fileBytes(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values?.isRegularFile == true else { return 0 }
        return Int64(values?.fileSize ?? 0)
    }
}
