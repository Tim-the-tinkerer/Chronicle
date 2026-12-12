import Darwin
import Foundation

/// Folders and hidden files the user can leave out before the first snapshot. The list is one level deep.
enum FolderSetup {
    struct Listing: Equatable {
        /// Directories directly inside the folder.
        var names: [String]
        /// Hidden files directly inside the folder. A name that does not start with a dot stays off this list.
        var files: [String]
        var unreadable: Bool
    }

    /// Directories directly inside `source`, including names that start with a dot,
    /// and hidden files beside them. `contentsOfDirectory(atPath:)` keeps those names.
    /// A symlink is not a directory: the snapshot stores the link and does not follow it,
    /// so a hidden symlink is listed with the files.
    static func folders(in source: URL) -> Listing {
        let root = source.resolvingSymlinksInPath().path
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: root)
        } catch {
            return Listing(names: [], files: [], unreadable: true)
        }
        var folders: [String] = []
        var files: [String] = []
        for name in names where isFolderName(name) {
            let path = (root as NSString).appendingPathComponent(name)
            var info = stat()
            if lstat(path, &info) != 0 { continue }
            if info.st_mode & S_IFMT == S_IFDIR {
                folders.append(name)
            } else if name.hasPrefix(".") {
                files.append(name)
            }
        }
        return Listing(names: folders.sorted(), files: files.sorted(), unreadable: false)
    }

    /// The checklist, folders and hidden files together, in name order.
    static func checklist(_ listing: Listing) -> [String] {
        (listing.names + listing.files).sorted()
    }

    /// The home directory itself. A folder inside it is not the home folder.
    static func isHomeRoot(_ source: URL) -> Bool {
        canonical(source) == canonical(URL(fileURLWithPath: NSHomeDirectory()))
    }

    /// A usual name starts left out.
    /// In the home folder, every hidden folder and hidden file starts left out too. Another folder does not.
    static func initialExcluded(_ listing: Listing, homeRoot: Bool = false) -> Set<String> {
        var excluded = Set(listing.names.filter { VaultConfig.defaultSkip.contains($0) })
        excluded.formUnion(listing.files.filter { VaultConfig.defaultSkip.contains($0) })
        if homeRoot {
            excluded.formUnion(listing.files)
            excluded.formUnion(listing.names.filter { $0.hasPrefix(".") })
        }
        return excluded
    }

    private static func canonical(_ url: URL) -> String {
        var path = url.resolvingSymlinksInPath().path
        while path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    static func matching(_ names: [String], query: String) -> [String] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return names }
        return names.filter { $0.lowercased().contains(needle) }
    }

    struct Result: Equatable {
        var name: String
        var skipNames: [String]
        var chunk: ChunkParams
    }

    /// The name in the list. A blank name keeps the folder's own name.
    /// `/`, `:`, and `\` become `-`, and a NUL is dropped, so this name can also name the snapshot folder.
    static func displayName(_ typed: String, fallback: String) -> String {
        let chosen = sanitized(typed)
        if !chosen.isEmpty { return chosen }
        let disk = sanitized(fallback)
        return disk.isEmpty ? "Folder" : disk
    }

    static func sanitized(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\u{0}", with: "")
            .components(separatedBy: CharacterSet(charactersIn: "/:\\"))
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A blank or unknown choice keeps the usual 8 / 32 / 128 KB sizes.
    static func result(
        typedName: String,
        diskName: String,
        folders: [String],
        excluded: Set<String>,
        chunk: ChunkParams = .standard
    ) -> Result {
        Result(
            name: displayName(typedName, fallback: diskName),
            skipNames: skipNames(folders: folders, excluded: excluded),
            chunk: chunk == .larger ? .larger : .standard
        )
    }

    /// The skip list after the user chooses which top-level directories stay in this history.
    /// A usual name that is already left out stays, even when that directory is included, so this window cannot store `.git` at every depth.
    /// A usual name the user already cleared stays cleared. This window does not put it back.
    /// A previous extra is dropped only when it is one of `directories` and it is included.
    /// A hidden file that was already left out is not a directory, so it stays.
    /// A directory that is not included is appended. It matches only the top of this folder.
    /// Order is the usual names that remain, then the extras that remain, then the directories just left out.
    static func membershipSkip(included: Set<String>, directories: [String], previous: [String]) -> [String] {
        let shown = Set(directories)
        let usual = Set(VaultConfig.defaultSkip)
        let kept = Set(previous)
        var names: [String] = []
        for name in VaultConfig.defaultSkip where kept.contains(name) {
            names.append(name)
        }
        for name in previous where !usual.contains(name) {
            if shown.contains(name) && included.contains(name) { continue }
            if !names.contains(name) {
                names.append(name)
            }
        }
        for name in directories where !included.contains(name) && !usual.contains(name) && !names.contains(name) {
            names.append(name)
        }
        return sanitize(names)
    }

    /// Names the first snapshot leaves out.
    /// `folders` is the checklist: directories and hidden files.
    /// A default stays unless that name is shown and the user cleared it.
    /// A checked name is added. Order is the defaults that remain, then the extras in list order.
    /// A checked file is not added to the usual names, so it matches only the top of this folder.
    static func skipNames(folders: [String], excluded: Set<String>) -> [String] {
        let shown = Set(folders)
        var names = VaultConfig.defaultSkip.filter { name in
            !shown.contains(name) || excluded.contains(name)
        }
        for folder in folders where excluded.contains(folder) && !names.contains(folder) {
            names.append(folder)
        }
        return sanitize(names)
    }

    static func sanitize(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var kept: [String] = []
        for name in raw where isFolderName(name) && seen.insert(name).inserted {
            kept.append(name)
        }
        return kept
    }

    static func isFolderName(_ name: String) -> Bool {
        if name.isEmpty || name == "." || name == ".." { return false }
        if name.contains("/") || name.contains("\0") { return false }
        return true
    }
}
