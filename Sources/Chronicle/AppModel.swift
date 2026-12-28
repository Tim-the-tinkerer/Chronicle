import AppKit
import Foundation

/// The main thread raises this. The snapshot queue reads it.
private final class SnapshotCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false

    func raise() {
        lock.lock()
        raised = true
        lock.unlock()
    }

    func clear() {
        lock.lock()
        raised = false
        lock.unlock()
    }

    func isSet() -> Bool {
        lock.lock()
        let value = raised
        lock.unlock()
        return value
    }
}

/// Launch catch-up. The folder list is published after the pace read.
/// An empty list before that is not the end of the pass, and a job already running
/// does not throw the list away.
struct CatchUpPass {
    var active = false
    var ready = false
    var queue: [String] = []

    mutating func begin() {
        active = true
        ready = false
        queue.removeAll()
    }

    mutating func cancel() {
        queue.removeAll()
        active = false
    }

    mutating func publish(_ ids: [String]) {
        guard active else { return }
        ready = true
        queue.append(contentsOf: ids)
    }

    /// The next folder, once the list is published and no job is running.
    /// Nil while the list is still unpublished, or while a job is running, leaves the pass active.
    mutating func take(working: Bool) -> String? {
        guard ready, !working else { return nil }
        if queue.isEmpty {
            active = false
            return nil
        }
        return queue.removeFirst()
    }

    mutating func forget(_ id: String, working: Bool) {
        queue.removeAll { $0 == id }
        if ready, queue.isEmpty, !working {
            active = false
        }
    }
}

final class AppModel: ObservableObject {
    @Published var libraries: [Library] = []
    @Published var selection: String?
    @Published var summaries: [SnapshotHead] = []
    /// True while the version list for the selected folder is being read.
    @Published var listingVersions = false
    /// New-byte figures for the version list. A missing parent file is measured once.
    @Published var glances: [String: VersionGlance] = [:]
    @Published var selectedSnapshotID: String?
    /// The top of the selected version. Opening a folder fills `childEntries`.
    @Published var rootEntries: [BrowserRow] = []
    /// One opened folder's names. The key is absent until that folder has been read.
    @Published var childEntries: [String: [BrowserRow]] = [:]
    /// True while the top of the selected version is being read.
    @Published var listing = false
    /// Matches for the filter. Empty until a search finishes.
    @Published var searchTree: [FileTree.Node] = []
    @Published var searching = false
    /// Folders recorded in the selected version. Filled when Restore Folder is used.
    @Published var folderPaths: [String] = []
    @Published var filter = ""
    @Published var selectedPath: String?
    @Published var labelText = ""
    @Published var banner = ""
    @Published var progressPath = ""
    @Published var busy = false
    /// True only while a snapshot is the job that set `busy`. Restore and the other jobs do not.
    @Published var snapshotActive = false
    /// The user asked the running snapshot to stop. The button stays disabled until it finishes.
    @Published var snapshotStopping = false
    @Published var totals: VaultTotals?
    @Published var latestDate: Date?
    @Published var skipLine = ""
    /// Bumped when the skip line is published. A version-list read that started earlier does not put the old line back.
    private var skipGeneration = 0

    /// Shows the skip list and retires any version-list read that already copied an older one.
    private func publishSkip(_ line: String) {
        skipGeneration += 1
        skipLine = line
    }
    @Published var selectedIsDirty = false
    @Published var thinningLog = ThinningLog.empty
    @Published var thinningReadable = true
    /// Last finished check for each folder. An empty check is how a quiet folder stops looking stuck.
    @Published var folderChecks: [String: FolderCheck] = [:]

    private let work = DispatchQueue(label: "com.tim.chronicle.work", qos: .userInitiated)
    /// Version browsing stays off the snapshot queue, so a launch check does not hold the file list.
    private let browse = DispatchQueue(label: "com.tim.chronicle.browse", qos: .userInitiated)
    /// The version list stays off the snapshot queue. Launch thinning of a large history
    /// must not leave that list blank.
    private let versionsQueue = DispatchQueue(label: "com.tim.chronicle.versions", qos: .userInitiated)
    /// Counting every stored chunk stays off the file list, and starts after that list is visible.
    private let totalsQueue = DispatchQueue(label: "com.tim.chronicle.totals", qos: .utility)
    private let watch = FolderWatch()
    private var timer: Timer?
    private var working = false
    private var dirty = Set<String>()
    private var dirtyGen: [String: Int] = [:]
    /// When an automatic check last finished without a new version. The schedule waits out
    /// that folder's interval instead of choosing it again on the next tick.
    private var lastAutomaticCheck: [String: Date] = [:]
    /// Last version time already known. A tick does not list that history again.
    private var savedAt: [String: Date] = [:]
    /// Folders whose version time is known, including a history that has no versions yet.
    private var versionKnown = Set<String>()
    /// When each folder last had its bytes read. The 15-minute check stays a fast read until this is a day old.
    private var lastDaily: [String: Date] = [:]
    /// Size and the last finished walk. A long folder waits behind shorter folders that are also due.
    private var folderPace: [String: FolderPace] = [:]
    /// Launch catch-up. Interval checks wait while `active` is set.
    /// The folder list is published after the pace read. An empty list before that is not the end of the pass.
    private var catchUpPass = CatchUpPass()
    /// Keeps the schedule out of App Nap while the window is hidden. The Mac can still sleep.
    private var scheduleActivity: NSObjectProtocol?
    /// Snapshot requests made while one is already running, in the order they were made.
    /// The label is the field at the moment of the request. A later edit belongs to a later request.
    private var pendingUser: [PendingSnapshot] = []
    /// A schedule check is reading the vault off the main thread.
    private var scheduling = false
    private let snapshotCancel = SnapshotCancel()
    private let defaultsKey = "chronicle.library"
    private let snapshotRootKey = "chronicle.snapshotRoot"
    private let networkRootKey = "chronicle.networkRoot"
    private let checksKey = "chronicle.checks"
    private let dailyKey = "chronicle.dailyRead"
    private let paceKey = "chronicle.pace"
    private var started = false
    private var thinNote = ""
    /// Bumped whenever a newer version list is scheduled. An older load does not replace it.
    private var listEpoch = 0
    /// `refresh` was asked for while a job was running.
    private var refreshPending = false
    /// The folder whose versions are on screen. A switch clears that list immediately.
    private var shownLibrary: String?
    /// True once Restore Folder has read this version's folder list, even when it is empty.
    private var foldersReady = false
    private var folderSnapshotID: String?
    /// Folders whose read is already running. A second open does not start another.
    private var loadingDirs = Set<String>()
    private var loadingFolders = false
    private var listingRoot = false
    /// Set when a version's top directory was read, including when that directory is empty.
    private var rootReadyID: String?
    /// The selected version's top folder could not be read. An empty list is not that failure.
    @Published var rootFailed = false
    private var rootTicket = 0
    private var searchTicket = 0
    private var searchTimer: Timer?
    /// Launch thinning and catch-up run once the selected version's top folder is visible.
    private var launchPassPending = false
    /// Vault paths whose stored-byte count is already queued. One walk at a time per vault.
    private var totalsInFlight = Set<String>()
    /// A count was asked for again while that walk was still running. The result in
    /// progress is not published, and one more walk starts when it finishes.
    private var totalsRerun = Set<String>()

    var selectedLibrary: Library? {
        libraries.first { $0.id == selection }
    }

    func isDirty(_ id: String) -> Bool {
        dirty.contains(id)
    }

    var selectedRow: BrowserRow? {
        guard let path = selectedPath else { return nil }
        if let row = rootEntries.first(where: { $0.path == path }) { return row }
        for children in childEntries.values {
            if let row = children.first(where: { $0.path == path }) { return row }
        }
        return searchRow(path)
    }

    /// A selected folder that has no file row yet. Restore Folder still uses the folder list.
    func folderDetailPath() -> String? {
        guard selectedRow == nil, let path = selectedPath, !path.isEmpty else { return nil }
        if folderPaths.contains(path) { return path }
        if searchTreeHasFolder(path) { return path }
        return nil
    }

    var idleLine: String {
        guard let library = selectedLibrary else {
            return "Add a folder. Each version stores only what changed."
        }
        if !FileManager.default.fileExists(atPath: library.source) {
            return "The folder is missing."
        }
        if !FileManager.default.fileExists(atPath: library.vault), !SnapshotPlace.isReachable(library.vault) {
            return "Snapshots are unavailable. Plug the drive back in, or choose another place."
        }
        if library.policy == "manual" {
            return selectedIsDirty ? "Changes since the last version." : "Watching. Snapshots are manual."
        }
        if selectedIsDirty, let when = nextDate {
            return "Changes waiting. Next version \(TimeText.display(when))."
        }
        if selectedIsDirty { return "Changes waiting." }
        return CheckLine.idle(
            saved: latestDate,
            check: folderChecks[library.id],
            fallback: "Watching. Nothing new since the last version."
        )
    }

    /// The folder row. Empty until a check finishes without a new version.
    func checkLine(_ id: String) -> String? {
        let saved = id == selection ? (latestDate ?? savedAt[id]) : savedAt[id]
        return CheckLine.text(saved: saved, check: folderChecks[id])
    }

    var snapshotLocation: String {
        guard let library = selectedLibrary else { return "External drive" }
        if FileManager.default.fileExists(atPath: library.vault) {
            return library.vault
        }
        if SnapshotPlace.isReachable(library.vault) {
            return library.vault
        }
        return "Unavailable. The drive may be unplugged."
    }

    var nextDate: Date? {
        guard let library = selectedLibrary, let interval = Policy.seconds(library.policy) else { return nil }
        return (latestDate ?? Date()).addingTimeInterval(interval)
    }

    func start() {
        if started {
            refresh()
            return
        }
        started = true
        launchPassPending = true
        loadLibraries()
        loadClocks()
        if selection == nil {
            selection = UserDefaults.standard.string(forKey: defaultsKey)
        }
        if selection == nil || !libraries.contains(where: { $0.id == selection }) {
            selection = libraries.first?.id
        }
        watch.onChange = { [weak self] root in
            DispatchQueue.main.async { self?.markDirty(root) }
        }
        rewatch()
        if scheduleActivity == nil {
            scheduleActivity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Checking watched folders on their schedule."
            )
        }
        timer?.invalidate()
        let timer = Timer(timeInterval: 20, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        refresh()
    }

    /// Edits made while the app was closed never produced a filesystem event.
    /// Save a version of each automatic folder when the fast check sees a change.
    /// A long folder waits until the shorter ones have been checked.
    private func catchUp() {
        let queued: [(id: String, vault: String)] = libraries.compactMap { library in
            guard Policy.seconds(library.policy) != nil else { return nil }
            guard FileManager.default.fileExists(atPath: library.source) else { return nil }
            guard SnapshotPlace.isReachable(library.vault) else { return nil }
            return (library.id, library.vault)
        }
        guard !queued.isEmpty else {
            catchUpPass.cancel()
            return
        }
        // Paths and the pace already known are copied here. One newest head per unknown folder, not the history.
        let known = folderPace
        work.async {
            var learned: [String: Int64] = [:]
            for item in queued where known[item.id] == nil {
                if let bytes = Vault.latestLogicalBytes(URL(fileURLWithPath: item.vault)) {
                    learned[item.id] = bytes
                }
            }
            DispatchQueue.main.async {
                var changed = false
                for (id, bytes) in learned where self.folderPace[id] == nil {
                    self.folderPace[id] = FolderPace(logicalBytes: bytes, walkSeconds: nil)
                    changed = true
                }
                if changed { self.persistClocks() }
                // Stop during this read cleared the launch pass. Do not start it again.
                guard self.catchUpPass.active else { return }
                let ids = Self.orderFolders(queued.map(\.id), long: self.longIDs())
                self.catchUpPass.publish(ids)
                self.catchUpNext()
            }
        }
    }

    private func longIDs() -> Set<String> {
        Set(folderPace.compactMap { id, pace in
            Self.isLongFolder(logicalBytes: pace.logicalBytes, walkSeconds: pace.walkSeconds) ? id : nil
        })
    }

    private func catchUpNext() {
        while let id = catchUpPass.take(working: working) {
            guard let library = libraries.first(where: { $0.id == id }),
                  Policy.seconds(library.policy) != nil,
                  FileManager.default.fileExists(atPath: library.source),
                  SnapshotPlace.isReachable(library.vault) else { continue }
            takeSnapshot(libraryID: id, reason: "catchup", verify: false) { [weak self] in
                self?.catchUpNext()
            }
            return
        }
    }

    private func endCatchUp() {
        catchUpPass.cancel()
    }

    private func forgetSchedule(_ id: String) {
        lastAutomaticCheck.removeValue(forKey: id)
        savedAt.removeValue(forKey: id)
        versionKnown.remove(id)
        lastDaily.removeValue(forKey: id)
        folderPace.removeValue(forKey: id)
        var checks = folderChecks
        checks.removeValue(forKey: id)
        folderChecks = checks
        persistClocks()
        catchUpPass.forget(id, working: working)
    }

    /// A version time we already read. Later ticks use this instead of listing the history.
    private func rememberSaved(_ id: String, created: String) {
        savedAt[id] = TimeText.parse(created) ?? Date()
        versionKnown.insert(id)
    }

    private func rememberListed(_ id: String, created: String) {
        guard let date = TimeText.parse(created) else { return }
        savedAt[id] = date
        versionKnown.insert(id)
    }

    private func isScheduled(_ reason: String) -> Bool {
        reason == "watch" || reason == "catchup" || reason == "daily"
    }

    private func noteCheck(_ id: String, nothingNew: Bool) {
        var checks = folderChecks
        checks[id] = FolderCheck(at: Date(), nothingNew: nothingNew)
        folderChecks = checks
        persistClocks()
    }

    /// A full read finished or was stopped. The next one waits a day, and the 15-minute check stays fast.
    private func noteDaily(_ id: String) {
        lastDaily[id] = Date()
        persistClocks()
    }

    /// A walk that finished. The size comes from a saved version when there is one.
    /// A stop does not call this: a partial walk must not make a large folder look quick.
    private func notePace(_ id: String, logicalBytes: Int64?, seconds: TimeInterval) {
        var pace = folderPace[id] ?? FolderPace(logicalBytes: 0, walkSeconds: nil)
        if let logicalBytes {
            pace.logicalBytes = logicalBytes
        }
        pace.walkSeconds = seconds
        folderPace[id] = pace
        persistClocks()
    }

    private func loadClocks() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: checksKey),
           let checks = try? JSONDecoder().decode([String: FolderCheck].self, from: data) {
            folderChecks = checks
        }
        if let data = defaults.data(forKey: dailyKey),
           let daily = try? JSONDecoder().decode([String: Date].self, from: data) {
            lastDaily = daily
        }
        if let data = defaults.data(forKey: paceKey),
           let pace = try? JSONDecoder().decode([String: FolderPace].self, from: data) {
            folderPace = pace
        }
    }

    private func persistClocks() {
        let defaults = UserDefaults.standard
        if let data = try? JSONEncoder().encode(folderChecks) {
            defaults.set(data, forKey: checksKey)
        }
        if let data = try? JSONEncoder().encode(lastDaily) {
            defaults.set(data, forKey: dailyKey)
        }
        if let data = try? JSONEncoder().encode(folderPace) {
            defaults.set(data, forKey: paceKey)
        }
    }

    func addFolder() {
        let picked = pickWatchedFolders(
            "Select one folder, or several. Chronicle keeps every version of each one, and stores only what changes."
        )
        guard !picked.isEmpty else { return }
        guard let answer = askWhere(moving: false, several: picked.count > 1) else { return }
        let chosen: URL?
        let flags: (isVolume: Bool, isEmpty: Bool, isVault: Bool)?
        let networkChoice: Bool
        switch answer {
        case .remembered(let root):
            if let reason = rejectedPlace(root, network: false) {
                banner = reason
                return
            }
            chosen = nil
            flags = nil
            networkChoice = false
        case .rememberedNetwork(let root):
            if let reason = rejectedPlace(root, network: true) {
                banner = reason
                return
            }
            chosen = nil
            flags = nil
            networkChoice = true
        case .choose:
            guard let place = pickSnapshotFolder(network: false) else { return }
            if let reason = rejectedPlace(place, network: false) {
                banner = reason
                return
            }
            chosen = place
            flags = folderFlags(place)
            networkChoice = false
        case .chooseNetwork:
            guard let place = pickSnapshotFolder(network: true) else { return }
            if let reason = rejectedPlace(place, network: true) {
                banner = reason
                return
            }
            chosen = place
            flags = folderFlags(place)
            networkChoice = true
        }
        installWatched(
            picked,
            answer: answer,
            chosen: chosen,
            flags: flags,
            networkChoice: networkChoice,
            policy: "quarter"
        )
    }

    /// Puts a history that is already on disk back on the list. The history is not rewritten.
    func addExistingHistory() {
        guard !working else {
            banner = "Chronicle is still finishing the last job."
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add"
        panel.message = "Choose a Chronicle history that is already on disk. It goes back on the list."
        if let library = selectedLibrary {
            panel.directoryURL = SnapshotPlace.beside(URL(fileURLWithPath: library.vault, isDirectory: true))
        } else if let drive = rememberedRootURL() {
            panel.directoryURL = drive
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard !working else {
            banner = "Chronicle is still finishing the last job."
            return
        }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        let vaultKey = PathGuard.standardized(resolved.path)
        if libraries.contains(where: { PathGuard.standardized($0.vault) == vaultKey }) {
            banner = "That history is already on the list."
            return
        }
        let config: VaultConfig
        do {
            config = try Vault.existingHistory(resolved)
        } catch {
            banner = error.localizedDescription
            return
        }
        let sourceKey = PathGuard.standardized(config.source)
        if libraries.contains(where: { PathGuard.standardized($0.source) == sourceKey }) {
            banner = "That folder already has a history."
            return
        }
        let id = libraries.contains(where: { $0.id == config.id }) ? UUID().uuidString : config.id
        let name = config.name.isEmpty ? resolved.lastPathComponent : config.name
        libraries.append(Library(
            id: id,
            name: name,
            source: config.source,
            vault: resolved.path,
            policy: "quarter",
            added: config.created.isEmpty ? TimeText.nowISO() : config.created
        ))
        selection = id
        saveLibraries()
        UserDefaults.standard.set(id, forKey: defaultsKey)
        publishSkip(config.skipNames.joined(separator: ", "))
        rewatch()
        refresh()
        banner = "\(name) is back on the list."
    }

    /// Adds or leaves out top-level directories in the selected history. The history stays on the list.
    /// A cleared directory is left out of the next snapshot. Older versions still have it.
    func editWatchedFolders() {
        guard !working else {
            banner = "Chronicle is still finishing the last job."
            return
        }
        guard let library = selectedLibrary else {
            banner = "Choose a backup first."
            return
        }
        if !SnapshotPlace.isReachable(library.vault) {
            banner = "Snapshots are unavailable. Plug the drive back in."
            return
        }
        if !FileManager.default.fileExists(atPath: library.source) {
            banner = "The folder is missing."
            return
        }
        let vault = URL(fileURLWithPath: library.vault, isDirectory: true)
        let source = URL(fileURLWithPath: library.source, isDirectory: true)
        let config: VaultConfig
        do {
            config = try Vault.config(vault)
        } catch {
            banner = error.localizedDescription
            return
        }
        if config.format != AppInfo.format {
            banner = "This history is \(config.format). Chronicle reads \(AppInfo.format)."
            return
        }
        let listing = FolderSetup.folders(in: source)
        if listing.unreadable {
            banner = "Chronicle could not list the folders here. The history was not changed."
            return
        }
        let directories = listing.names.filter { !VaultConfig.defaultSkip.contains($0) }
        let skipped = Set(config.skipNames)
        let included = Set(directories.filter { !skipped.contains($0) })
        guard let next = WatchedFoldersPanel(
            historyName: library.name,
            directories: directories,
            included: included,
            previous: config.skipNames
        ).run() else { return }
        guard !working else {
            banner = "Chronicle is still finishing the last job."
            return
        }
        guard libraries.contains(where: { $0.id == library.id && $0.vault == library.vault }) else {
            banner = "Choose a backup first."
            return
        }
        if next == config.skipNames {
            publishSkip(next.joined(separator: ", "))
            banner = "The next snapshot of \(library.name) uses this list."
            return
        }
        do {
            let stored = try Vault.setSkipNames(vault: vault, skipNames: next)
            publishSkip(stored.skipNames.joined(separator: ", "))
        } catch {
            banner = error.localizedDescription
            return
        }
        banner = "The next snapshot of \(library.name) uses this list."
    }

    /// Adds folders beside the selected backup. Each keeps its own history there.
    func addToSelectedBackup() {
        guard !working else {
            banner = "Chronicle is still finishing the last job."
            return
        }
        guard let library = selectedLibrary else {
            banner = "Choose a backup first."
            return
        }
        if !SnapshotPlace.isReachable(library.vault) {
            banner = "Snapshots are unavailable. Plug the drive back in."
            return
        }
        let place = SnapshotPlace.beside(URL(fileURLWithPath: library.vault, isDirectory: true))
        let network = SnapshotPlace.isNetworkShare(place)
        if let reason = rejectedPlace(place, network: network) {
            banner = reason
            return
        }
        let picked = pickWatchedFolders(
            "These folders keep a history with \(library.name). Each one is its own history there."
        )
        guard !picked.isEmpty else { return }
        installWatched(
            picked,
            answer: network ? .chooseNetwork : .choose,
            chosen: place,
            flags: (isVolume: false, isEmpty: false, isVault: false),
            networkChoice: network,
            policy: library.policy
        )
    }

    private func pickWatchedFolders(_ message: String) -> [(path: String, diskName: String)] {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Watch"
        panel.message = message
        guard panel.runModal() == .OK else { return [] }
        var picked: [(path: String, diskName: String)] = []
        var seen = Set<String>()
        var alreadyWatched = false
        for url in panel.urls {
            let path = url.resolvingSymlinksInPath().path
            let key = PathGuard.standardized(path)
            if !seen.insert(key).inserted { continue }
            if libraries.contains(where: { PathGuard.standardized($0.source) == key }) {
                alreadyWatched = true
                continue
            }
            let disk = url.lastPathComponent
            picked.append((path, disk.isEmpty ? "Folder" : disk))
        }
        if picked.isEmpty, alreadyWatched {
            banner = "That folder already has a history."
        }
        return picked
    }

    private func installWatched(
        _ picked: [(path: String, diskName: String)],
        answer: PlaceAnswer,
        chosen: URL?,
        flags: (isVolume: Bool, isEmpty: Bool, isVault: Bool)?,
        networkChoice: Bool,
        policy: String
    ) {
        // An empty folder is the vault when one library is added. Several libraries each get a folder inside it.
        let nestInEmptyFolder = picked.count > 1 && flags?.isEmpty == true && flags?.isVolume != true
        var added: [(id: String, skip: [String])] = []
        var problem: String?
        var rememberedRoot: URL?
        for (index, source) in picked.enumerated() {
            let sourceURL = URL(fileURLWithPath: source.path, isDirectory: true)
            let title = picked.count > 1 ? "\(source.diskName) (\(index + 1) of \(picked.count))" : source.diskName
            // The place panel has returned. Each list opens on its own. Snapshots start after the last one.
            guard let setup = FolderSetupPanel(folderName: title, diskName: source.diskName, source: sourceURL).run() else {
                continue
            }
            let id = UUID().uuidString
            let name = setup.name
            let vault: URL
            switch answer {
            case .remembered(let root), .rememberedNetwork(let root):
                let child = SnapshotPlace.child(in: root, name: name)
                if let reason = placementProblem(child, source: sourceURL, current: nil) {
                    problem = reason
                    if picked.count > 1 {
                        noteSetupProblem(reason)
                    }
                    continue
                }
                vault = child
            case .choose, .chooseNetwork:
                guard let chosen, let flags else { continue }
                do {
                    vault = try SnapshotPlace.locate(
                        name: name,
                        id: id,
                        onThisMacRoot: URL(fileURLWithPath: "/"),
                        chosen: chosen,
                        isVolume: flags.isVolume,
                        isEmpty: nestInEmptyFolder ? false : flags.isEmpty,
                        isVault: flags.isVault,
                        source: sourceURL,
                        current: nil
                    )
                } catch {
                    let reason = error.localizedDescription
                    problem = reason
                    if picked.count > 1 {
                        noteSetupProblem(reason)
                    }
                    continue
                }
                if rememberedRoot == nil {
                    rememberedRoot = nestInEmptyFolder
                        ? chosen.resolvingSymlinksInPath().standardizedFileURL
                        : SnapshotPlace.rememberedRoot(
                            chosen: chosen,
                            isVolume: flags.isVolume,
                            isEmpty: flags.isEmpty
                        )
                }
            }
            do {
                try Vault.prepare(
                    vault: vault,
                    source: sourceURL,
                    name: name,
                    skipNames: setup.skipNames,
                    chunk: setup.chunk
                )
            } catch {
                let reason = error.localizedDescription
                problem = reason
                if picked.count > 1 {
                    noteSetupProblem(reason)
                }
                continue
            }
            libraries.append(Library(
                id: id,
                name: name,
                source: source.path,
                vault: vault.path,
                policy: policy,
                added: TimeText.nowISO()
            ))
            added.append((id, setup.skipNames))
            selection = id
        }
        guard let last = added.last else {
            if let problem, picked.count == 1 {
                banner = problem
            }
            return
        }
        if let rememberedRoot {
            let key = networkChoice ? networkRootKey : snapshotRootKey
            UserDefaults.standard.set(rememberedRoot.path, forKey: key)
        }
        saveLibraries()
        UserDefaults.standard.set(last.id, forKey: defaultsKey)
        publishSkip(last.skip.joined(separator: ", "))
        rewatch()
        for item in added {
            takeSnapshot(libraryID: item.id, reason: "first", verify: false)
        }
    }

    /// A place that cannot hold one folder of a several-folder setup. The sentence is the same one a single folder shows in the status line.
    private func noteSetupProblem(_ text: String) {
        let alert = NSAlert()
        alert.messageText = text
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    func removeSelectedLibrary() {
        guard let library = selectedLibrary else { return }
        if working {
            banner = "Chronicle is still finishing the last job."
            return
        }
        let alert = NSAlert()
        alert.messageText = "Remove \(library.name)?"
        alert.informativeText = "The folder stays where it is. The history can stay on disk, or it can be deleted."
        alert.addButton(withTitle: "Remove from List")
        alert.addButton(withTitle: "Remove and Delete History")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        alert.buttons[2].keyEquivalent = "\u{1b}"
        let response = alert.runModal()
        if response == .alertThirdButtonReturn { return }
        if working {
            banner = "Chronicle is still finishing the last job."
            return
        }
        let deleteHistory = response == .alertSecondButtonReturn
        let id = library.id
        libraries.removeAll { $0.id == id }
        dirty.remove(id)
        forgetSchedule(id)
        Vault.discardRowGlances(URL(fileURLWithPath: library.vault))
        if selection == id {
            selection = libraries.first?.id
            UserDefaults.standard.set(selection, forKey: defaultsKey)
        }
        saveLibraries()
        rewatch()
        if deleteHistory {
            do {
                try Vault.removeVault(URL(fileURLWithPath: library.vault))
                banner = "Removed \(library.name) and its history."
            } catch {
                banner = "Removed \(library.name). \(error.localizedDescription)"
            }
        } else {
            banner = "Removed \(library.name). History is still on disk."
        }
        refresh()
    }

    func setPolicy(_ policy: String) {
        guard let id = selection, let index = libraries.firstIndex(where: { $0.id == id }) else { return }
        libraries[index].policy = policy
        saveLibraries()
    }

    func takeSnapshot(
        libraryID: String? = nil,
        reason: String = "manual",
        verify: Bool = false,
        label prepared: SnapshotLabel? = nil,
        completion: (() -> Void)? = nil
    ) {
        let id = libraryID ?? selection
        guard let id, let library = libraries.first(where: { $0.id == id }) else {
            completion?()
            return
        }
        let resolved = prepared ?? SnapshotLabel.resolve(
            libraryID: libraryID,
            selection: selection,
            reason: reason,
            field: labelText
        )
        if working {
            // Stop is already winding this snapshot down. Queuing would start the next
            // folder the moment it ends.
            if snapshotStopping {
                return
            }
            if reason != "catchup" {
                pendingUser.append(PendingSnapshot(id: id, reason: reason, verify: verify, label: resolved))
            }
            return
        }
        if !FileManager.default.fileExists(atPath: library.source) {
            banner = "The folder is missing."
            completion?()
            return
        }
        if !SnapshotPlace.isReachable(library.vault) {
            banner = "Snapshots are unavailable. Plug the drive back in, or choose another place."
            completion?()
            return
        }
        if !SnapshotPlace.holdsSnapshots(URL(fileURLWithPath: library.vault)) {
            banner = "Chronicle keeps snapshots on an external drive."
            completion?()
            return
        }
        working = true
        busy = true
        snapshotActive = true
        snapshotStopping = false
        snapshotCancel.clear()
        progressPath = ""
        listEpoch += 1
        refreshPending = true
        let stampLabel = resolved.stamped
        let name = library.name
        if reason == "catchup" {
            banner = "Checking \(name)…"
        } else {
            banner = verify ? "Re-reading every file…" : "Reading the folder…"
        }
        let generation = dirtyGen[id] ?? 0
        let label = resolved.text
        let source = URL(fileURLWithPath: library.source)
        let vault = URL(fileURLWithPath: library.vault)
        let cancelFlag = snapshotCancel
        var lastProgress = Date.distantPast
        work.async {
            // Time the walk that runs. A stop leaves the previous pace in place,
            // so cutting a large folder off does not make it look quick.
            let started = Date()
            var walked: TimeInterval = 0
            var timed = false
            var paceBytes: Int64?
            do {
                let snap = try Vault.snapshot(
                    source: source,
                    vault: vault,
                    label: label,
                    reason: reason,
                    verify: verify,
                    progress: { path in
                        let now = Date()
                        if now.timeIntervalSince(lastProgress) < 0.08 { return }
                        lastProgress = now
                        DispatchQueue.main.async { self.progressPath = path }
                    },
                    isCancelled: { cancelFlag.isSet() }
                )
                walked = Date().timeIntervalSince(started)
                timed = true
                paceBytes = snap?.stats.logicalBytes
                let heads = try Vault.listHeads(vault)
                let shown = Vault.rowGlances(vault: vault, heads: heads)
                let history = Vault.thinningHistory(vault)
                let skip = (try? Vault.config(vault).skipNames.joined(separator: ", ")) ?? VaultConfig.defaultSkip.joined(separator: ", ")
                DispatchQueue.main.async {
                    // finishWork clears the flag. Read it first, or a late stop looks like a normal save.
                    let stoppedLate = cancelFlag.isSet()
                    let stillHere = self.selection == id
                    if stillHere { self.refreshPending = false }
                    self.finishWork()
                    if self.dirtyGen[id] == generation {
                        self.dirty.remove(id)
                    }
                    if let snap {
                        self.rememberSaved(id, created: snap.created)
                        self.noteCheck(id, nothingNew: false)
                    } else if self.isScheduled(reason) {
                        self.lastAutomaticCheck[id] = Date()
                        self.noteCheck(id, nothingNew: true)
                    }
                    if verify {
                        self.noteDaily(id)
                    }
                    self.notePace(id, logicalBytes: paceBytes, seconds: walked)
                    self.selectedIsDirty = self.dirty.contains(self.selection ?? "")
                    if stillHere {
                        self.listingVersions = false
                        self.shownLibrary = id
                        self.summaries = heads
                        self.glances = shown
                        self.latestDate = heads.first.flatMap { TimeText.parse($0.created) }
                        self.thinningLog = history.log
                        self.thinningReadable = history.readable
                        self.publishSkip(skip)
                        self.loadTotals(vault: vault, libraryID: id)
                        if SnapshotLabel.shouldClearField(stamped: stampLabel, applied: label, field: self.labelText) {
                            self.labelText = ""
                        }
                        if let snap {
                            self.loadRoot(snap.id)
                        } else if let current = self.selectedSnapshotID, heads.contains(where: { $0.id == current }) {
                            self.loadRoot(current)
                        } else if let first = heads.first {
                            self.loadRoot(first.id)
                        } else {
                            self.clearBrowser()
                            self.selectedSnapshotID = nil
                        }
                    }
                    if let snap {
                        var line = self.resultLine(snap)
                        if snap.pruned == 0, !self.thinNote.isEmpty {
                            line += " " + self.thinNote
                        }
                        self.thinNote = ""
                        if stoppedLate {
                            line += " Stop came after this version was saved."
                        }
                        self.banner = stillHere ? line : "\(name): \(line)"
                    } else if reason == "catchup" {
                        if self.banner.hasPrefix("Checking") || stoppedLate { self.banner = self.thinNote }
                    } else if stillHere {
                        self.banner = "Nothing changed."
                    } else if self.banner == "Reading the folder…" || self.banner == "Re-reading every file…" || stoppedLate {
                        self.banner = self.thinNote
                    }
                    if stoppedLate {
                        self.pendingUser.removeAll()
                        self.endCatchUp()
                    } else {
                        self.resumeWork(completion)
                    }
                }
            } catch {
                if !timed {
                    walked = Date().timeIntervalSince(started)
                }
                let seconds = walked
                let bytes = paceBytes
                DispatchQueue.main.async {
                    let cancelled = (error as? ChronicleError)?.code == .snapshotCancelled
                    self.finishWork()
                    if cancelled {
                        self.banner = "Stopped. The version was not saved."
                        self.lastAutomaticCheck[id] = Date()
                        if verify { self.noteDaily(id) }
                        self.pendingUser.removeAll()
                        self.endCatchUp()
                    } else {
                        if Self.recordsWalkPace(snapshotReturned: timed) {
                            self.notePace(id, logicalBytes: bytes, seconds: seconds)
                        }
                        if self.isScheduled(reason) {
                            self.lastAutomaticCheck[id] = Date()
                        }
                        if verify { self.noteDaily(id) }
                        self.banner = error.localizedDescription
                        self.resumeWork(completion)
                    }
                }
            }
        }
    }

    /// Asks the running snapshot to stop before the version is published.
    func stopSnapshot() {
        guard snapshotActive, !snapshotStopping else {
            if !snapshotActive {
                banner = "No snapshot is running."
            }
            return
        }
        snapshotStopping = true
        snapshotCancel.raise()
        pendingUser.removeAll()
        endCatchUp()
        banner = "Stopping…"
    }

    private func resumeWork(_ completion: (() -> Void)?) {
        if !pendingUser.isEmpty {
            let pending = pendingUser.removeFirst()
            takeSnapshot(
                libraryID: pending.id,
                reason: pending.reason,
                verify: pending.verify,
                label: pending.label,
                completion: completion
            )
            return
        }
        if let completion {
            completion()
            return
        }
        catchUpNext()
    }

    func refresh() {
        guard let library = selectedLibrary else {
            listEpoch += 1
            shownLibrary = nil
            listingVersions = false
            summaries = []
            glances = [:]
            clearBrowser()
            selectedSnapshotID = nil
            totals = nil
            latestDate = nil
            publishSkip("")
            thinningLog = .empty
            thinningReadable = true
            noteBrowserReady()
            return
        }
        // The previous folder's versions stay in `summaries` until this returns.
        // Clear them now so Delete and Restore cannot use that folder's ids with this one.
        if shownLibrary != library.id {
            shownLibrary = library.id
            summaries = []
            glances = [:]
            clearBrowser()
            selectedSnapshotID = nil
            totals = nil
            latestDate = nil
            thinningLog = .empty
            thinningReadable = true
        }
        listingVersions = true
        if working {
            refreshPending = true
            return
        }
        let vault = URL(fileURLWithPath: library.vault)
        guard FileManager.default.fileExists(atPath: vault.path) else {
            listEpoch += 1
            listingVersions = false
            summaries = []
            glances = [:]
            clearBrowser()
            selectedSnapshotID = nil
            totals = nil
            latestDate = nil
            publishSkip(VaultConfig.defaultSkip.joined(separator: ", "))
            thinningLog = .empty
            thinningReadable = true
            noteBrowserReady()
            return
        }
        if totals == nil, let cached = TotalsMemory.read(vault.path) {
            totals = cached
        }
        listEpoch += 1
        let epoch = listEpoch
        let libraryID = library.id
        let seenSkip = skipGeneration
        // Launch thinning and a snapshot share `work`. The version list must not wait on that walk.
        versionsQueue.async {
            let heads = (try? Vault.listHeads(vault)) ?? []
            let shown = Vault.storedGlances(heads)
            let skip = (try? Vault.config(vault).skipNames.joined(separator: ", ")) ?? VaultConfig.defaultSkip.joined(separator: ", ")
            let history = Vault.thinningHistory(vault)
            DispatchQueue.main.async {
                guard epoch == self.listEpoch, !self.working, self.selection == libraryID else { return }
                self.listingVersions = false
                self.shownLibrary = libraryID
                self.summaries = heads
                self.glances = shown
                self.latestDate = heads.first.flatMap { TimeText.parse($0.created) }
                if let created = heads.first?.created {
                    self.rememberListed(libraryID, created: created)
                }
                if seenSkip == self.skipGeneration {
                    self.skipLine = skip
                }
                self.thinningLog = history.log
                self.thinningReadable = history.readable
                if let current = self.selectedSnapshotID, heads.contains(where: { $0.id == current }) {
                    self.loadRoot(current)
                } else if let first = heads.first {
                    self.loadRoot(first.id)
                } else {
                    self.clearBrowser()
                    self.selectedSnapshotID = nil
                    self.noteBrowserReady()
                }
            }
        }
    }

    /// The top directory of one version. A folder inside it is read when it is opened.
    func loadRoot(_ id: String) {
        guard let library = selectedLibrary else { return }
        if rootReadyID == id {
            noteBrowserReady()
            return
        }
        if listingRoot && selectedSnapshotID == id { return }
        selectedSnapshotID = id
        listingRoot = true
        listing = true
        rootFailed = false
        rootReadyID = nil
        rootTicket += 1
        let ticket = rootTicket
        rootEntries = []
        childEntries = [:]
        loadingDirs.removeAll()
        dropFolderList()
        let libraryID = library.id
        let vault = URL(fileURLWithPath: library.vault)
        scheduleSearch()
        browse.async {
            let listed: [BrowserRow]
            do {
                listed = try Vault.listDirectory(vault, id, "")
            } catch {
                DispatchQueue.main.async {
                    guard ticket == self.rootTicket, self.selection == libraryID, self.selectedSnapshotID == id else { return }
                    self.listingRoot = false
                    self.listing = false
                    self.rootFailed = true
                    self.rootEntries = []
                    if !self.busy { self.banner = error.localizedDescription }
                    self.noteBrowserReady()
                }
                return
            }
            DispatchQueue.main.async {
                guard ticket == self.rootTicket, self.selection == libraryID, self.selectedSnapshotID == id else { return }
                self.listingRoot = false
                self.listing = false
                self.rootReadyID = id
                self.rootEntries = listed
                self.noteBrowserReady()
            }
        }
    }

    /// Reads one folder the user opened. The names already read are kept.
    func ensureDirectory(_ path: String) {
        guard !path.isEmpty, let id = selectedSnapshotID, let library = selectedLibrary else { return }
        if childEntries[path] != nil || loadingDirs.contains(path) { return }
        loadingDirs.insert(path)
        let libraryID = library.id
        let vault = URL(fileURLWithPath: library.vault)
        browse.async {
            let listed: [BrowserRow]
            do {
                listed = try Vault.listDirectory(vault, id, path)
            } catch {
                DispatchQueue.main.async {
                    self.loadingDirs.remove(path)
                    guard self.selection == libraryID, self.selectedSnapshotID == id else { return }
                    if !self.busy { self.banner = error.localizedDescription }
                }
                return
            }
            DispatchQueue.main.async {
                self.loadingDirs.remove(path)
                guard self.selection == libraryID, self.selectedSnapshotID == id else { return }
                var copy = self.childEntries
                copy[path] = listed
                self.childEntries = copy
            }
        }
    }

    /// A filter walks the version off the first paint and keeps the matches.
    func scheduleSearch() {
        searchTimer?.invalidate()
        searchTicket += 1
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, let id = selectedSnapshotID, let library = selectedLibrary else {
            searching = false
            searchTree = []
            return
        }
        searching = true
        searchTree = []
        let ticket = searchTicket
        let libraryID = library.id
        let vault = URL(fileURLWithPath: library.vault)
        searchTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            self?.runSearch(vault: vault, id: id, libraryID: libraryID, query: query, ticket: ticket)
        }
    }

    func restoreSelected() {
        guard !working, let library = selectedLibrary, let id = selectedSnapshotID else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Restore Here"
        panel.message = "Chronicle writes a new folder here. The watched folder is left alone."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard !working else {
            banner = "Chronicle is still finishing the last job."
            return
        }
        let stamp = Self.folderStamp(TimeText.parse(summaries.first { $0.id == id }?.created ?? "") ?? Date())
        let dest = uniqueDestination(url, name: "\(library.name) \(stamp)")
        let vault = URL(fileURLWithPath: library.vault)
        begin("Restoring…")
        work.async {
            do {
                try Vault.restore(vault: vault, snapshot: id, dest: dest, allowInsideSource: false)
                DispatchQueue.main.async {
                    self.finishJob()
                    self.banner = "Restored to \(dest.path)"
                    NSWorkspace.shared.activateFileViewerSelecting([dest])
                }
            } catch {
                DispatchQueue.main.async {
                    self.finishJob()
                    self.banner = error.localizedDescription
                }
            }
        }
    }

    @Published private(set) var previewURL: URL?
    /// The file Quick Look is showing, or the first file while it is still being prepared.
    @Published private(set) var previewCopy: PreviewCopy?
    /// True from Space or Preview until the panel is closed. Arrow keys follow the list while this is set.
    @Published private(set) var previewSession = false
    /// The read in progress. Nil once the file on screen is ready and nothing is replacing it.
    @Published private(set) var previewProgress: Progress?
    /// The row Quick Look asked the file list to reveal. The list scrolls only for this, not for its own arrows.
    @Published var previewAnchor: String?

    private var shownCopy: PreviewCopy?
    private var loadingCopy: PreviewCopy?
    private var shownKey: PreviewTarget?
    private var loadingKey: PreviewTarget?
    /// Bumped so a preview scheduled for an earlier row does not start.
    private var followGeneration = 0

    private struct PreviewTarget: Equatable {
        var vault: String
        var snapshot: String
        var path: String
    }

    var previewOpen: Bool { previewSession }

    var canPreview: Bool {
        guard !busy, selectedLibrary != nil, selectedSnapshotID != nil,
              let row = selectedRow, row.kind == "file" else { return false }
        return row.change != "removed" && row.change != "unread"
    }

    func dismissPreview() {
        followGeneration += 1
        let retiring = copiesToRetire()
        guard previewSession || previewURL != nil || !retiring.isEmpty else { return }
        // Clear the binding before Quick Look writes nil back, or that write calls in
        // here again and discards the file twice.
        previewSession = false
        loadingCopy = nil
        shownCopy = nil
        loadingKey = nil
        shownKey = nil
        previewCopy = nil
        previewProgress = nil
        previewAnchor = nil
        previewURL = nil
        for copy in retiring { copy.discard() }
    }

    func togglePreview() {
        if previewSession { dismissPreview(); return }
        guard canPreview else { return }
        previewSession = true
        startPreviewNow()
    }

    /// Quick Look stays open. A regular file replaces the one on screen. A folder keeps the last file.
    func followPreviewSelection() {
        guard previewSession else { return }
        guard let target = currentPreviewTarget(), canPreview else {
            followGeneration += 1
            cancelLoading()
            return
        }
        if loadingKey != target { cancelLoading() }
        if shownKey == target && loadingCopy == nil {
            followGeneration += 1
            return
        }
        if loadingKey == target { return }
        followGeneration += 1
        let generation = followGeneration
        // A held arrow moves the highlight every repeat and reads only the row it stops on.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.followGeneration == generation, self.previewSession else { return }
            self.startPreviewNow()
        }
    }

    private func startPreviewNow() {
        guard previewSession, let target = currentPreviewTarget(), canPreview else { return }
        if loadingKey == target { return }
        if shownKey == target && loadingCopy == nil { return }
        let copy: PreviewCopy
        do { copy = try PreviewCopy() }
        catch {
            banner = "Preview failed. " + error.localizedDescription
            if shownCopy == nil && loadingCopy == nil { dismissPreview() }
            return
        }
        cancelLoading()
        loadingCopy = copy
        loadingKey = target
        previewProgress = copy.progress
        if shownCopy == nil { previewCopy = copy }
        let vault = URL(fileURLWithPath: target.vault)
        // Serialize reads with pruning and relocation. Only the current request may present.
        work.async {
            let result = Result {
                try Vault.previewFile(vault: vault, snapshot: target.snapshot, path: target.path, copy: copy)
            }
            DispatchQueue.main.async {
                self.finishPreview(copy, target: target, result: result)
            }
        }
    }

    private func finishPreview(_ copy: PreviewCopy, target: PreviewTarget, result: Result<URL, Error>) {
        guard loadingCopy === copy else {
            copy.discard()
            return
        }
        guard previewSession, currentPreviewTarget() == target else {
            cancelLoading()
            return
        }
        switch result {
        case .success(let url):
            let retired = shownCopy
            shownCopy = copy
            shownKey = target
            loadingCopy = nil
            loadingKey = nil
            previewCopy = copy
            previewProgress = nil
            // Swap the open panel onto this file. Setting nil first would close it.
            previewURL = url
            guard let retired, retired !== copy else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    retired.discard()
                    return
                }
                guard retired !== self.shownCopy, retired !== self.loadingCopy else { return }
                retired.discard()
            }
        case .failure(let error):
            loadingCopy = nil
            loadingKey = nil
            previewProgress = nil
            copy.discard()
            if shownCopy == nil {
                previewCopy = nil
                if !(error is CancellationError) {
                    banner = "Preview failed. " + error.localizedDescription
                }
                dismissPreview()
                return
            }
            if previewCopy === copy { previewCopy = shownCopy }
            if error is CancellationError { return }
            banner = "Preview failed. " + error.localizedDescription
        }
    }

    private func cancelLoading() {
        guard let loading = loadingCopy else { return }
        loadingCopy = nil
        loadingKey = nil
        previewProgress = nil
        if previewCopy === loading { previewCopy = shownCopy }
        loading.discard()
    }

    private func currentPreviewTarget() -> PreviewTarget? {
        guard let library = selectedLibrary, let id = selectedSnapshotID, let path = selectedPath else { return nil }
        return PreviewTarget(vault: library.vault, snapshot: id, path: path)
    }

    private func copiesToRetire() -> [PreviewCopy] {
        var seen = Set<ObjectIdentifier>()
        var out: [PreviewCopy] = []
        for copy in [loadingCopy, shownCopy, previewCopy].compactMap({ $0 }) {
            let id = ObjectIdentifier(copy)
            if seen.insert(id).inserted { out.append(copy) }
        }
        return out
    }

    func restoreSelectedFile() {
        guard !working, let library = selectedLibrary, let id = selectedSnapshotID, let row = selectedRow else {
            banner = "Choose a file in this version."
            return
        }
        if row.kind == "dir" {
            banner = "Choose a file to restore."
            return
        }
        if row.change == "unread" {
            banner = "Chronicle could not read that file, so this version does not have it."
            return
        }
        if row.change == "removed" {
            banner = "That file is gone in this version. Restore it from the previous one."
            return
        }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = (row.path as NSString).lastPathComponent
        panel.prompt = "Restore"
        panel.message = "The watched folder is left alone."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard !working else {
            banner = "Chronicle is still finishing the last job."
            return
        }
        let vault = URL(fileURLWithPath: library.vault)
        let path = row.path
        begin("Restoring \(path)…")
        work.async {
            do {
                try Vault.restoreFile(vault: vault, snapshot: id, path: path, dest: url, allowInsideSource: false)
                DispatchQueue.main.async {
                    self.finishJob()
                    self.banner = "Restored \(path)"
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            } catch {
                DispatchQueue.main.async {
                    self.finishJob()
                    self.banner = error.localizedDescription
                }
            }
        }
    }

    /// One file goes back to its path in the watched folder.
    /// The current folder is saved first when it has changed. The copy finishes before that file is replaced.
    func putBackSelectedFile() {
        guard !working, let library = selectedLibrary, let id = selectedSnapshotID, let row = selectedRow else {
            banner = "Choose a file in this version."
            return
        }
        if row.kind == "dir" {
            banner = "Choose a file to restore."
            return
        }
        if row.change == "unread" {
            banner = "Chronicle could not read that file, so this version does not have it."
            return
        }
        if row.change == "removed" {
            banner = "That file is gone in this version. Restore it from the previous one."
            return
        }
        if !FileManager.default.fileExists(atPath: library.source) {
            banner = "The folder is missing."
            return
        }
        let path = row.path
        let name = (path as NSString).lastPathComponent
        let source = URL(fileURLWithPath: library.source)
        let vault = URL(fileURLWithPath: library.vault)
        let alert = NSAlert()
        alert.messageText = "Put \(name) back?"
        alert.informativeText = "Chronicle writes the saved copy first. The file in the watched folder is replaced only after that copy is complete. Edits since the last version are saved first."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Put Back")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[1].keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard !working else {
            banner = "Chronicle is still finishing the last job."
            return
        }
        begin("Putting \(name) back…")
        work.async {
            do {
                let dest = try Vault.putBack(vault: vault, snapshot: id, path: path, source: source)
                DispatchQueue.main.async {
                    self.finishJob()
                    self.banner = "Put back \(path)"
                    NSWorkspace.shared.activateFileViewerSelecting([dest])
                }
            } catch {
                DispatchQueue.main.async {
                    self.finishJob()
                    self.banner = error.localizedDescription
                }
            }
        }
    }

    func restoreSelectedDirectory() {
        guard !working else {
            banner = "Chronicle is still finishing the last job."
            return
        }
        guard let library = selectedLibrary, let id = selectedSnapshotID else {
            banner = "Choose a folder in this version."
            return
        }
        if foldersReady, folderSnapshotID == id {
            presentDirectoryRestore(library: library, id: id)
            return
        }
        if loadingFolders { return }
        loadingFolders = true
        banner = "Reading folders…"
        let libraryID = library.id
        let vault = URL(fileURLWithPath: library.vault)
        browse.async {
            let folders: [String]
            do {
                folders = try Vault.foldersInVersion(vault, id)
            } catch {
                DispatchQueue.main.async {
                    self.loadingFolders = false
                    guard self.selection == libraryID, self.selectedSnapshotID == id else { return }
                    self.banner = error.localizedDescription
                }
                return
            }
            DispatchQueue.main.async {
                self.loadingFolders = false
                guard self.selection == libraryID, self.selectedSnapshotID == id, !self.working else {
                    if self.working { self.banner = "Chronicle is still finishing the last job." }
                    return
                }
                self.folderPaths = folders
                self.folderSnapshotID = id
                self.foldersReady = true
                if self.banner == "Reading folders…" { self.banner = "" }
                self.presentDirectoryRestore(library: library, id: id)
            }
        }
    }

    private func presentDirectoryRestore(library: Library, id: String) {
        guard !folderPaths.isEmpty else {
            banner = "This version has no folders. Restore Version writes the whole folder."
            return
        }
        let vault = URL(fileURLWithPath: library.vault)
        let snapshot = id
        let paths = folderPaths
        let preferred = RestoreTarget.preferred(path: selectedPath, row: selectedRow, folders: paths)
        guard let path = FolderPickPanel(paths: paths, preferred: preferred).run() else { return }
        guard !working else {
            banner = "Chronicle is still finishing the last job."
            return
        }
        guard paths.contains(path), RelPath.isSafe(path) else {
            banner = "That folder is not in this version."
            return
        }
        let name = (path as NSString).lastPathComponent
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Restore Here"
        panel.message = "Chronicle creates a new folder named \"\(name)\" here and puts the saved files inside it. The watched folder is left alone."
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard !working else {
            banner = "Chronicle is still finishing the last job."
            return
        }
        let dest = uniqueDestination(url, name: name)
        begin("Restoring \(name)…")
        work.async {
            do {
                try Vault.restoreDirectory(vault: vault, snapshot: snapshot, path: path, dest: dest, allowInsideSource: false)
                DispatchQueue.main.async {
                    self.finishJob()
                    self.banner = "Restored to \(dest.path)"
                    NSWorkspace.shared.activateFileViewerSelecting([dest])
                }
            } catch {
                DispatchQueue.main.async {
                    self.finishJob()
                    self.banner = error.localizedDescription
                }
            }
        }
    }

    private func dropFolderList() {
        folderPaths = []
        foldersReady = false
        folderSnapshotID = nil
    }

    private func clearBrowser() {
        rootEntries = []
        childEntries = [:]
        loadingDirs.removeAll()
        searchTree = []
        searching = false
        searchTicket += 1
        searchTimer?.invalidate()
        searchTimer = nil
        listing = false
        listingRoot = false
        rootFailed = false
        rootReadyID = nil
        rootTicket += 1
        selectedPath = nil
        dropFolderList()
    }

    /// The top folder is visible, or there is nothing to show. Counting files and launch
    /// thinning start here, so they do not hold that folder back.
    private func noteBrowserReady() {
        if let library = selectedLibrary {
            let vault = URL(fileURLWithPath: library.vault)
            if FileManager.default.fileExists(atPath: vault.path) {
                loadTotals(vault: vault, libraryID: library.id)
            }
        }
        guard launchPassPending else { return }
        launchPassPending = false
        catchUpPass.begin()
        let vaults = libraries.map { (name: $0.name, vault: $0.vault) }
        let nameEach = vaults.count > 1
        work.async {
            var thinned: [(name: String, result: PruneResult)] = []
            var recount = false
            for item in vaults {
                let vault = URL(fileURLWithPath: item.vault)
                guard FileManager.default.fileExists(atPath: vault.path) else { continue }
                let outcome = (try? Vault.healOutcome(vault)) ?? Vault.HealOutcome(pruned: .none, recount: false)
                if outcome.pruned.count > 0 {
                    thinned.append((item.name, outcome.pruned))
                } else if outcome.recount {
                    recount = true
                }
            }
            let reload = !thinned.isEmpty
            DispatchQueue.main.async {
                if !thinned.isEmpty {
                    self.thinNote = ThinText.report(thinned, nameEach: nameEach)
                    self.banner = self.thinNote
                }
                // The list on screen is already current when nothing was removed.
                if reload {
                    self.refresh()
                } else if recount, let library = self.selectedLibrary {
                    let vault = URL(fileURLWithPath: library.vault)
                    if FileManager.default.fileExists(atPath: vault.path) {
                        self.loadTotals(vault: vault, libraryID: library.id)
                    }
                }
                self.catchUp()
            }
        }
    }

    private func loadTotals(vault: URL, libraryID: String) {
        let path = vault.path
        if totalsInFlight.contains(path) {
            totalsRerun.insert(path)
            return
        }
        totalsInFlight.insert(path)
        totalsQueue.async {
            let measured = try? Vault.totals(vault)
            DispatchQueue.main.async {
                // The version rows from this same count are still being read.
                // A request that arrived meanwhile must not publish this figure.
                guard self.totalsInFlight.contains(path), !self.totalsRerun.contains(path) else { return }
                guard self.selection == libraryID, let measured else { return }
                self.totals = measured
                TotalsMemory.write(path, measured)
            }
            let heads = (try? Vault.listHeads(vault)) ?? []
            let shown = Vault.rowGlances(vault: vault, heads: heads)
            DispatchQueue.main.async {
                let again = self.totalsRerun.remove(path) != nil
                self.totalsInFlight.remove(path)
                if again, self.selection == libraryID {
                    self.loadTotals(vault: vault, libraryID: libraryID)
                    return
                }
                guard self.selection == libraryID else { return }
                self.glances = shown
            }
        }
    }

    private func runSearch(vault: URL, id: String, libraryID: String, query: String, ticket: Int) {
        browse.async {
            let tree: [FileTree.Node]
            do {
                let found = try Vault.findEntries(vault, id, query)
                tree = FileTree.make(rows: found.rows, folders: found.folders, query: "")
            } catch {
                DispatchQueue.main.async {
                    guard ticket == self.searchTicket else { return }
                    self.searching = false
                    self.searchTree = []
                    if !self.busy { self.banner = error.localizedDescription }
                }
                return
            }
            DispatchQueue.main.async {
                guard ticket == self.searchTicket, self.selection == libraryID, self.selectedSnapshotID == id else { return }
                let current = self.filter.trimmingCharacters(in: .whitespacesAndNewlines)
                guard current.lowercased() == query.lowercased() else { return }
                self.searching = false
                self.searchTree = tree
            }
        }
    }

    private func searchRow(_ path: String) -> BrowserRow? {
        var pending = searchTree
        while let node = pending.popLast() {
            if node.path == path { return node.row }
            if let children = node.children {
                pending.append(contentsOf: children)
            }
        }
        return nil
    }

    private func searchTreeHasFolder(_ path: String) -> Bool {
        var pending = searchTree
        while let node = pending.popLast() {
            if node.path == path { return node.children != nil }
            if let children = node.children {
                pending.append(contentsOf: children)
            }
        }
        return false
    }

    func deleteSelectedSnapshot() {
        guard !working, let library = selectedLibrary, let id = selectedSnapshotID else { return }
        let alert = NSAlert()
        alert.messageText = "Delete this version?"
        alert.informativeText = "Chunks that no other version uses are removed. The watched folder is left alone."
        alert.addButton(withTitle: "Delete Version")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        alert.buttons[1].keyEquivalent = "\u{1b}"
        if alert.runModal() != .alertFirstButtonReturn { return }
        guard !working else {
            banner = "Chronicle is still finishing the last job."
            return
        }
        let libraryID = library.id
        let vault = URL(fileURLWithPath: library.vault)
        begin("Deleting…")
        work.async {
            let outcome: Result<Int64, Error>
            do {
                outcome = .success(try Vault.delete(vault: vault, id: id))
            } catch {
                outcome = .failure(error)
            }
            let heads = (try? Vault.listHeads(vault)) ?? []
            let shown = Vault.storedGlances(heads)
            let history = Vault.thinningHistory(vault)
            DispatchQueue.main.async {
                self.finishJob()
                self.showHistory(libraryID: libraryID, heads: heads, shown: shown, history: history)
                guard !self.busy else { return }
                switch outcome {
                case .success(let freed):
                    self.banner = "Deleted the version. Freed \(ByteText.string(freed))."
                case .failure(let error):
                    self.banner = error.localizedDescription
                }
            }
        }
    }

    func cleanSelected() {
        guard !working, let library = selectedLibrary else { return }
        let libraryID = library.id
        let vault = URL(fileURLWithPath: library.vault)
        begin("Cleaning unused chunks…")
        work.async {
            let outcome: Result<CleanResult, Error>
            do {
                outcome = .success(try Vault.clean(vault))
            } catch {
                outcome = .failure(error)
            }
            let heads = (try? Vault.listHeads(vault)) ?? []
            let shown = Vault.storedGlances(heads)
            let history = Vault.thinningHistory(vault)
            DispatchQueue.main.async {
                self.finishJob()
                self.showHistory(libraryID: libraryID, heads: heads, shown: shown, history: history)
                guard !self.busy else { return }
                switch outcome {
                case .success(let cleaned):
                    if cleaned.thinning.count > 0 {
                        self.banner = ThinText.sentence(
                            names: ThinText.names(cleaned.thinning),
                            freed: cleaned.freed,
                            complete: cleaned.thinning.complete
                        )
                    } else {
                        self.banner = "Freed \(ByteText.string(cleaned.freed))."
                    }
                case .failure(let error):
                    self.banner = error.localizedDescription
                }
            }
        }
    }

    func revealSource() {
        guard let library = selectedLibrary else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: library.source)
    }

    func revealVault() {
        guard let library = selectedLibrary else { return }
        if !FileManager.default.fileExists(atPath: library.vault) {
            banner = SnapshotPlace.isReachable(library.vault)
                ? "That history is not on disk yet."
                : "Snapshots are unavailable. Plug the drive back in, or choose another place."
            return
        }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: library.vault)
    }

    func chooseSnapshotPlace() {
        if working {
            banner = "Chronicle is still finishing the last job."
            return
        }
        guard let library = selectedLibrary else {
            rememberDefaultOnly()
            return
        }
        if !FileManager.default.fileExists(atPath: library.vault) || !SnapshotPlace.isReachable(library.vault) {
            banner = "Snapshots are unavailable. Plug the drive back in."
            return
        }
        guard let answer = askWhere(moving: true) else { return }
        let sourceURL = URL(fileURLWithPath: library.source, isDirectory: true)
        let current = URL(fileURLWithPath: library.vault, isDirectory: true)
        let dest: URL
        switch answer {
        case .remembered(let root), .rememberedNetwork(let root):
            let network = isNetworkChoice(answer)
            if let reason = rejectedPlace(root, network: network) {
                banner = reason
                return
            }
            let child = SnapshotPlace.child(in: root, name: library.name)
            if let problem = placementProblem(child, source: sourceURL, current: current) {
                banner = problem
                return
            }
            dest = child
        case .choose, .chooseNetwork:
            let network = isNetworkChoice(answer)
            guard let picked = pickSnapshotFolder(network: network) else { return }
            if let reason = rejectedPlace(picked, network: network) {
                banner = reason
                return
            }
            let flags = folderFlags(picked)
            do {
                dest = try SnapshotPlace.locate(
                    name: library.name,
                    id: library.id,
                    onThisMacRoot: URL(fileURLWithPath: "/"),
                    chosen: picked,
                    isVolume: flags.isVolume,
                    isEmpty: flags.isEmpty,
                    isVault: flags.isVault,
                    source: sourceURL,
                    current: current
                )
            } catch {
                banner = error.localizedDescription
                return
            }
            let root = SnapshotPlace.rememberedRoot(
                chosen: picked,
                isVolume: flags.isVolume,
                isEmpty: flags.isEmpty
            )
            UserDefaults.standard.set(root.path, forKey: network ? networkRootKey : snapshotRootKey)
        }
        if samePlace(dest, current) {
            banner = "Snapshots are already stored there."
            return
        }
        guard !working else {
            banner = "Chronicle is still finishing the last job."
            return
        }
        let id = library.id
        begin("Moving snapshots…")
        work.async {
            do {
                try Vault.relocate(from: current, to: dest) {
                    var failure: String?
                    DispatchQueue.main.sync {
                        guard let index = self.libraries.firstIndex(where: { $0.id == id }) else {
                            failure = "That folder is no longer in the list. The original history was left where it is."
                            return
                        }
                        let previous = self.libraries[index].vault
                        self.libraries[index].vault = dest.path
                        do {
                            try self.writeLibraries()
                        } catch {
                            self.libraries[index].vault = previous
                            failure = "Could not save the new location. The original history was left where it is."
                        }
                    }
                    if let failure {
                        throw ChronicleError.fail(failure)
                    }
                }
                DispatchQueue.main.async {
                    self.finishJob()
                    self.banner = "Snapshots are in \(dest.path)."
                }
            } catch {
                DispatchQueue.main.async {
                    self.finishJob()
                    self.banner = error.localizedDescription
                }
            }
        }
    }

    func verifySelected() {
        guard let library = selectedLibrary else { return }
        if working {
            banner = "Chronicle is still finishing the last job."
            return
        }
        let vault = URL(fileURLWithPath: library.vault)
        begin("Checking history…")
        var lastProgress = Date.distantPast
        work.async {
            do {
                let report = try Vault.verifyHistory(vault: vault) { path in
                    let now = Date()
                    if now.timeIntervalSince(lastProgress) < 0.08 { return }
                    lastProgress = now
                    DispatchQueue.main.async { self.progressPath = path }
                }
                DispatchQueue.main.async {
                    self.finishJob()
                    self.banner = report.summary
                    if !report.problems.isEmpty {
                        self.presentVerify(report)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.finishJob()
                    self.banner = error.localizedDescription
                }
            }
        }
    }

    private func presentVerify(_ report: HistoryCheck) {
        let alert = NSAlert()
        alert.messageText = report.summary
        alert.informativeText = report.detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    func resultLine(_ snap: Snapshot) -> String {
        let stats = snap.stats
        let body: String
        if stats.newChunkBytes == 0 && stats.addedFiles == 0 && stats.changedFiles == 0 && stats.removedFiles == 0 {
            body = "Nothing new. The folder is \(ByteText.string(stats.logicalBytes))."
        } else {
            body = "\(ByteText.string(stats.newChunkBytes)) new. A full copy would have been \(ByteText.string(stats.logicalBytes))."
        }
        var line = body
        if let status = stats.statusLine {
            line = "\(status). \(body)"
        }
        if snap.pruned > 0 {
            line += " " + ThinText.sentence(
                names: ThinText.names(snap.pruneDetail),
                freed: snap.pruneDetail.freed,
                complete: snap.pruneDetail.complete
            )
        }
        return line
    }

    private func tick() {
        guard !working, !scheduling, !catchUpPass.active, !launchPassPending else { return }
        let now = Date()
        let candidates = libraries.map { library in
            (
                id: library.id,
                source: library.source,
                vault: library.vault,
                interval: Policy.seconds(library.policy),
                latest: savedAt[library.id],
                checked: lastAutomaticCheck[library.id],
                known: versionKnown.contains(library.id) || lastAutomaticCheck[library.id] != nil
            )
        }
        guard candidates.contains(where: { $0.interval != nil }) else { return }
        scheduling = true
        let long = longIDs()
        work.async {
            var ready: [(id: String, interval: TimeInterval?, dirty: Bool, latest: Date?, checked: Date?)] = []
            var seed: (id: String, vault: String, interval: TimeInterval, checked: Date?)?
            for item in candidates {
                guard item.interval != nil else { continue }
                if !FileManager.default.fileExists(atPath: item.source) { continue }
                if !SnapshotPlace.isReachable(item.vault) { continue }
                if item.known {
                    ready.append((item.id, item.interval, false, item.latest, item.checked))
                } else if seed == nil, let interval = item.interval {
                    seed = (item.id, item.vault, interval, item.checked)
                }
            }
            var seeded: (id: String, latest: Date?)?
            if let seed {
                let latest = Vault.latestDate(URL(fileURLWithPath: seed.vault))
                seeded = (seed.id, latest)
                ready.append((seed.id, seed.interval, false, latest, seed.checked))
            }
            let chosen = Self.dueFolder(ready, now: now, long: long)
            DispatchQueue.main.async {
                self.scheduling = false
                if let seeded {
                    self.versionKnown.insert(seeded.id)
                    if let latest = seeded.latest {
                        self.savedAt[seeded.id] = latest
                    }
                }
                guard !self.launchPassPending, !self.catchUpPass.active, !self.working, let chosen else { return }
                let full = CheckLine.wantsFullRead(last: self.lastDaily[chosen], now: Date())
                self.takeSnapshot(libraryID: chosen, reason: full ? "daily" : "watch", verify: full)
            }
        }
    }

    /// The first folder whose own interval has passed since its latest version or its last empty check.
    /// A long folder waits until every shorter folder that is also due has been checked.
    static func nextDue(
        _ items: [(id: String, interval: TimeInterval, latest: Date?, checked: Date?)],
        now: Date,
        long: Set<String> = []
    ) -> String? {
        let ranked = items.filter { !long.contains($0.id) } + items.filter { long.contains($0.id) }
        for item in ranked {
            let recent = [item.latest, item.checked].compactMap { $0 }.max()
            if let recent, now.timeIntervalSince(recent) < item.interval { continue }
            return item.id
        }
        return nil
    }

    /// Shorter folders keep their order. Long folders move behind them and keep theirs.
    static func orderFolders(_ ids: [String], long: Set<String>) -> [String] {
        ids.filter { !long.contains($0) } + ids.filter { long.contains($0) }
    }

    /// A snapshot that returned finished its walk. A throw did not. Recording the time until a
    /// throw would replace a long folder's pace with a fraction of a second.
    static func recordsWalkPace(snapshotReturned: Bool) -> Bool {
        snapshotReturned
    }

    /// The label stored on one snapshot. A manual or first snapshot of the selected folder uses the
    /// field. A waiting request keeps the field from the moment it was asked, so the snapshot that
    /// finishes first cannot clear a label typed for the next one. Another folder does not take it.
    struct SnapshotLabel: Equatable {
        var text: String
        var stamped: Bool

        static func resolve(libraryID: String?, selection: String?, reason: String, field: String) -> SnapshotLabel {
            let stamped = (libraryID == nil || libraryID == selection) && (reason == "manual" || reason == "first")
            return SnapshotLabel(
                text: stamped ? field.trimmingCharacters(in: .whitespacesAndNewlines) : "",
                stamped: stamped
            )
        }

        /// The field is cleared only when it still shows the label this snapshot stored.
        static func shouldClearField(stamped: Bool, applied: String, field: String) -> Bool {
            stamped && field.trimmingCharacters(in: .whitespacesAndNewlines) == applied
        }
    }

    private struct PendingSnapshot {
        var id: String
        var reason: String
        var verify: Bool
        var label: SnapshotLabel
    }

    /// A finished walk of two minutes or more is a long folder.
    /// Until a walk has been timed, 20 GiB of logical size is enough to wait.
    static func isLongFolder(logicalBytes: Int64, walkSeconds: TimeInterval?) -> Bool {
        if let walkSeconds {
            return walkSeconds >= 120
        }
        return logicalBytes >= Int64(20) * 1024 * 1024 * 1024
    }

    /// The first automatic folder whose interval has passed. A missed change still qualifies.
    /// `dirty` is ignored: the interval is the gate, not a filesystem event.
    /// A long folder waits behind shorter folders that are also due. Its own interval still applies.
    static func dueFolder(
        _ items: [(id: String, interval: TimeInterval?, dirty: Bool, latest: Date?, checked: Date?)],
        now: Date,
        long: Set<String> = []
    ) -> String? {
        let automatic = items.compactMap { item -> (id: String, interval: TimeInterval, latest: Date?, checked: Date?)? in
            guard let interval = item.interval else { return nil }
            return (item.id, interval, item.latest, item.checked)
        }
        return nextDue(automatic, now: now, long: long)
    }

    private func markDirty(_ root: String) {
        let standard = PathGuard.canonical(root)
        guard let library = libraries.first(where: { PathGuard.canonical($0.source) == standard }) else { return }
        dirtyGen[library.id, default: 0] += 1
        dirty.insert(library.id)
        if library.id == selection { selectedIsDirty = true }
    }

    private func rewatch() {
        watch.setRoots(libraries.map(\.source))
    }

    private func begin(_ message: String) {
        working = true
        busy = true
        progressPath = ""
        banner = message
        listEpoch += 1
        refreshPending = true
    }

    private func finishWork() {
        working = false
        busy = false
        snapshotActive = false
        snapshotStopping = false
        snapshotCancel.clear()
        progressPath = ""
        if refreshPending {
            refreshPending = false
            refresh()
        }
    }

    /// A restore, delete, verify, clean, or move. A snapshot queued during it runs next,
    /// then any launch check that was waiting.
    private func finishJob() {
        finishWork()
        resumeWork(nil)
    }

    /// The version list and thinning log for one library, after a delete or a cleanup.
    /// A job that `finishJob` just started does not put the old rows back: this write is later.
    private func showHistory(
        libraryID: String,
        heads: [SnapshotHead],
        shown: [String: VersionGlance],
        history: ThinningHistory
    ) {
        guard selection == libraryID else { return }
        listingVersions = false
        shownLibrary = libraryID
        summaries = heads
        glances = shown
        latestDate = heads.first.flatMap { TimeText.parse($0.created) }
        thinningLog = history.log
        thinningReadable = history.readable
        if let current = selectedSnapshotID, heads.contains(where: { $0.id == current }) {
            loadRoot(current)
        } else if let first = heads.first {
            loadRoot(first.id)
        } else {
            clearBrowser()
            selectedSnapshotID = nil
            noteBrowserReady()
        }
    }

    private enum PlaceAnswer {
        case remembered(URL)
        case rememberedNetwork(URL)
        case choose
        case chooseNetwork
    }

    /// The first button is the external drive. A network share is never that button.
    private func askWhere(moving: Bool, several: Bool = false) -> PlaceAnswer? {
        let alert = NSAlert()
        alert.messageText = moving
            ? "Where should these snapshots move?"
            : "Where should Chronicle keep the snapshots?"
        alert.informativeText = moving
            ? "The history moves to an external drive. A network share is a separate choice. The watched folder stays where it is."
            : several
                ? "Chronicle keeps each history on an external drive. A network share is a separate choice. Each watched folder gets its own history there."
                : "Chronicle keeps the history on an external drive. A network share is a separate choice. The watched folder stays where it is."
        let drive = rememberedRootURL()
        let share = rememberedNetworkURL()
        var actions: [PlaceAnswer] = []
        if let drive {
            alert.addButton(withTitle: "On \(placeTitle(drive))")
            actions.append(.remembered(drive))
            alert.addButton(withTitle: "Choose Drive…")
            actions.append(.choose)
        } else {
            alert.addButton(withTitle: "Choose Drive…")
            actions.append(.choose)
        }
        if let share {
            alert.addButton(withTitle: "On \(placeTitle(share))")
            actions.append(.rememberedNetwork(share))
        }
        alert.addButton(withTitle: "Choose Network Share…")
        actions.append(.chooseNetwork)
        alert.addButton(withTitle: "Cancel")
        alert.buttons[actions.count].keyEquivalent = "\u{1b}"
        let response = alert.runModal()
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard index >= 0, index < actions.count else { return nil }
        return actions[index]
    }

    private func rememberDefaultOnly() {
        guard let answer = askWhere(moving: false) else { return }
        switch answer {
        case .remembered, .rememberedNetwork:
            banner = "New folders will keep their history there."
        case .choose, .chooseNetwork:
            let network = isNetworkChoice(answer)
            guard let picked = pickSnapshotFolder(network: network) else { return }
            if let reason = rejectedPlace(picked, network: network) {
                banner = reason
                return
            }
            let flags = folderFlags(picked)
            if flags.isVault {
                banner = "That folder is already a Chronicle history."
                return
            }
            let root = SnapshotPlace.rememberedRoot(
                chosen: picked,
                isVolume: flags.isVolume,
                isEmpty: flags.isEmpty
            )
            UserDefaults.standard.set(root.path, forKey: network ? networkRootKey : snapshotRootKey)
            banner = "New folders will keep their history in \(root.path)."
        }
    }

    private func pickSnapshotFolder(network: Bool) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Store Here"
        panel.message = network
            ? "Choose a folder on a network share. The watched folder is not moved."
            : "Choose a folder on an external drive. The watched folder is not moved."
        if network, let share = rememberedNetworkURL() {
            panel.directoryURL = share
        } else if let drive = rememberedRootURL() {
            panel.directoryURL = drive
        }
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    private func isNetworkChoice(_ answer: PlaceAnswer) -> Bool {
        switch answer {
        case .rememberedNetwork, .chooseNetwork: return true
        case .remembered, .choose: return false
        }
    }

    /// A drive choice stays a drive. A network choice stays a network share.
    private func rejectedPlace(_ url: URL, network: Bool) -> String? {
        if network {
            return SnapshotPlace.isNetworkShare(url) ? nil : "Choose a folder on a network share."
        }
        if SnapshotPlace.isNetworkShare(url) {
            return "Choose Network Share for a network volume."
        }
        return SnapshotPlace.isExternalDrive(url) ? nil : "Chronicle keeps snapshots on an external drive."
    }

    private func rememberedRootURL() -> URL? {
        guard let raw = UserDefaults.standard.string(forKey: snapshotRootKey), !raw.isEmpty else { return nil }
        let url = URL(fileURLWithPath: raw, isDirectory: true)
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        if path.hasPrefix("/Volumes/") {
            guard SnapshotPlace.isReachable(path) else { return nil }
        } else if !FileManager.default.fileExists(atPath: path) {
            return nil
        }
        guard SnapshotPlace.isExternalDrive(url) else { return nil }
        return url
    }

    private func rememberedNetworkURL() -> URL? {
        guard let raw = UserDefaults.standard.string(forKey: networkRootKey), !raw.isEmpty else { return nil }
        let url = URL(fileURLWithPath: raw, isDirectory: true)
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        if path.hasPrefix("/Volumes/") {
            guard SnapshotPlace.isReachable(path) else { return nil }
        } else if !FileManager.default.fileExists(atPath: path) {
            return nil
        }
        guard SnapshotPlace.isNetworkShare(url) else { return nil }
        return url
    }

    private func placeTitle(_ url: URL) -> String {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        if path.hasPrefix("/Volumes/") {
            let parts = path.split(separator: "/")
            if parts.count >= 2 {
                let volumeRoot = URL(fileURLWithPath: "/Volumes/\(parts[1])", isDirectory: true)
                if let name = try? volumeRoot.resourceValues(forKeys: [.volumeNameKey]).volumeName, !name.isEmpty {
                    return name
                }
                return String(parts[1])
            }
        }
        let name = url.lastPathComponent
        return name.isEmpty ? "this Mac" : name
    }

    private func folderFlags(_ url: URL) -> (isVolume: Bool, isEmpty: Bool, isVault: Bool) {
        let values = try? url.resourceValues(forKeys: [.isVolumeKey])
        let isVolume = values?.isVolume == true
        let format = (try? String(contentsOf: url.appendingPathComponent("FORMAT"), encoding: .utf8)) ?? ""
        let isVault = format.trimmingCharacters(in: .whitespacesAndNewlines) == AppInfo.format
        let isEmpty: Bool
        if let items = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
            isEmpty = items.allSatisfy { $0.lastPathComponent == ".DS_Store" }
        } else {
            isEmpty = false
        }
        return (isVolume, isEmpty, isVault)
    }

    private func placementProblem(_ vault: URL, source: URL, current: URL?) -> String? {
        let vaultPath = vault.resolvingSymlinksInPath().standardizedFileURL.path
        let sourcePath = source.resolvingSymlinksInPath().standardizedFileURL.path
        if vaultPath == sourcePath || PathGuard.isInside(vaultPath, of: sourcePath) || PathGuard.isInside(sourcePath, of: vaultPath) {
            return "Choose a place outside the watched folder."
        }
        if let current {
            let currentPath = current.resolvingSymlinksInPath().standardizedFileURL.path
            if vaultPath == currentPath {
                return "Snapshots are already stored there."
            }
            if PathGuard.isInside(vaultPath, of: currentPath) || PathGuard.isInside(currentPath, of: vaultPath) {
                return "Choose a place outside the current snapshots."
            }
        }
        return nil
    }

    private func samePlace(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.resolvingSymlinksInPath().standardizedFileURL.path == rhs.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private func supportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Chronicle", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func librariesURL() -> URL {
        supportDirectory().appendingPathComponent("libraries.json")
    }

    private func loadLibraries() {
        guard let libraries = try? JSONFile.read([Library].self, from: librariesURL()) else { return }
        self.libraries = libraries
    }

    private func saveLibraries() {
        try? writeLibraries()
    }

    private func writeLibraries() throws {
        try JSONFile.write(libraries, to: librariesURL(), pretty: true)
    }

    private func uniqueDestination(_ parent: URL, name: String) -> URL {
        var url = parent.appendingPathComponent(name)
        var number = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = parent.appendingPathComponent("\(name) \(number)")
            number += 1
        }
        return url
    }

    private static func folderStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        return formatter.string(from: date)
    }
}

/// The last stored-byte count for each vault, so the header can show it before the next walk.
private enum TotalsMemory {
    static let key = "chronicle.totalsCache"

    static func read(_ path: String) -> VaultTotals? {
        guard let data = UserDefaults.standard.data(forKey: key),
              let stored = try? JSONDecoder().decode([String: VaultTotals].self, from: data) else {
            return nil
        }
        return stored[path]
    }

    static func write(_ path: String, _ totals: VaultTotals) {
        var stored: [String: VaultTotals] = [:]
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([String: VaultTotals].self, from: data) {
            stored = decoded
        }
        stored[path] = totals
        guard let data = try? JSONEncoder().encode(stored) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}
