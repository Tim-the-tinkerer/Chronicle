import AppKit
import SwiftUI
import QuickLook

struct ContentView: View {
    @ObservedObject var model: AppModel
    /// Day ids the user has opened. The newest day is not in here; it stays open.
    @State private var expandedDays: Set<String> = []
    @State private var thinningOpen = false
    /// Folders the user has opened in the version tree. A filter does not write this.
    @State private var openFolders: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            header
            hairline
            if model.libraries.isEmpty {
                emptyState
            } else {
                HStack(spacing: 0) {
                    libraries
                        .frame(width: 230)
                    hairlineVertical
                    versions
                        .frame(width: 268)
                    hairlineVertical
                    browser
                }
            }
            hairline
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg)
        .onAppear { model.start() }
        .quickLookPreview(Binding<URL?>(
            get: { model.previewURL },
            set: { if $0 == nil { model.dismissPreview() } }
        ))
        .onChange(of: model.selection) { _ in model.dismissPreview(); model.refresh() }
        .onChange(of: model.selectedSnapshotID) { _ in model.dismissPreview() }
        .onChange(of: model.selectedPath) { _ in model.followPreviewSelection() }
    }

    private var header: some View {
        let copies = model.totals?.rawCopyBytes
            ?? model.summaries.reduce(Int64(0)) { $0 + $1.stats.logicalBytes }
        let stored = model.totals.map { ByteText.string($0.storedBytes) } ?? "…"
        let saved: String
        if let totals = model.totals {
            saved = totals.savedPercent.map { "\($0)%" } ?? "—"
        } else {
            saved = "…"
        }
        return HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Chronicle")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Text(AppInfo.tagline)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.muted)
            }
            Spacer()
            if !model.summaries.isEmpty {
                stat("Stored", stored)
                stat("Full copies", ByteText.string(copies))
                stat("Saved", saved)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(title.uppercased())
                .font(.system(size: 9, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(Theme.muted)
            Text(value)
                .font(.system(size: 16, weight: .semibold, design: .rounded))
                .foregroundStyle(title == "Saved" ? Theme.green : Theme.amberBright)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Spacer()
            Text("Watch a folder.\nKeep every version.\nStore only what changed.")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(Theme.text)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
            Text("A full copy of every version is the expensive way.\nChronicle keeps the bytes that are new.")
                .font(.system(size: 13))
                .foregroundStyle(Theme.muted)
                .multilineTextAlignment(.center)
            Button("Add Folder…") { model.addFolder() }
                .buttonStyle(ChronicleButtonStyle(kind: .primary))
                .padding(.top, 6)
            Button("Add Existing History…") { model.addExistingHistory() }
                .buttonStyle(ChronicleButtonStyle())
                .disabled(model.busy)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var libraries: some View {
        VStack(spacing: 0) {
            paneTitle("Folders") {
                Button("Add") { model.addFolder() }
                    .buttonStyle(ChronicleButtonStyle(kind: .secondary))
            }
            List(selection: $model.selection) {
                ForEach(model.libraries) { library in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            if model.selection == library.id && model.selectedIsDirty {
                                Circle().fill(Theme.amber).frame(width: 6, height: 6)
                            }
                            Text(library.name)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Theme.text)
                        }
                        Text(library.source)
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.muted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let line = model.checkLine(library.id) {
                            Text(line)
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.muted)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 3)
                    .tag(library.id)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            VStack(alignment: .leading, spacing: 8) {
                Picker("Schedule", selection: Binding(
                    get: { model.selectedLibrary?.policy ?? "manual" },
                    set: { model.setPolicy($0) }
                )) {
                    Text("Manual").tag("manual")
                    Text("Every 15 minutes").tag("quarter")
                    Text("Hourly").tag("hour")
                    Text("Daily").tag("day")
                }
                .labelsHidden()
                .pickerStyle(.menu)
                Text("Skips \(model.skipLine)")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(2)
                Button("Folders…") { model.editWatchedFolders() }
                    .buttonStyle(ChronicleButtonStyle())
                    .disabled(model.busy || model.selectedLibrary == nil)
                Text("Snapshots")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.muted)
                Text(model.snapshotLocation)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(2)
                    .truncationMode(.middle)
                Button("Store…") { model.chooseSnapshotPlace() }
                    .buttonStyle(ChronicleButtonStyle())
                    .disabled(model.busy)
                Button("Add to This…") { model.addToSelectedBackup() }
                    .buttonStyle(ChronicleButtonStyle())
                    .disabled(model.busy || model.selectedLibrary == nil)
                Button("Add History…") { model.addExistingHistory() }
                    .buttonStyle(ChronicleButtonStyle())
                    .disabled(model.busy)
                HStack {
                    Button("Folder") { model.revealSource() }
                        .buttonStyle(ChronicleButtonStyle())
                    Button("History") { model.revealVault() }
                        .buttonStyle(ChronicleButtonStyle())
                    Spacer()
                    Button("Remove") { model.removeSelectedLibrary() }
                        .buttonStyle(ChronicleButtonStyle(kind: .danger))
                        .disabled(model.busy)
                }
            }
            .padding(12)
        }
        .background(Theme.panel)
    }

    private var versions: some View {
        VStack(spacing: 0) {
            paneTitle("Versions") {
                Button("Verify") { model.verifySelected() }
                    .buttonStyle(ChronicleButtonStyle(kind: .secondary))
                    .disabled(model.busy || model.selectedLibrary == nil)
            }
            Group {
                if model.summaries.isEmpty {
                    Text(model.listingVersions ? "Reading versions…" : "No versions yet.")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(selection: $model.selectedSnapshotID) {
                        ForEach(versionDays) { day in
                            if day.opensFlat {
                                if day.showsHeader {
                                    Section {
                                        versionRows(day)
                                    } header: {
                                        dayLabel(day)
                                    }
                                } else {
                                    versionRows(day)
                                }
                            } else {
                                DisclosureGroup(isExpanded: expanded(day.id)) {
                                    versionRows(day)
                                } label: {
                                    dayLabel(day)
                                }
                            }
                        }
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(.hidden)
                }
            }
            .onChange(of: model.selection) { _ in
                expandedDays = []
                thinningOpen = false
                openFolders = []
            }
            .onChange(of: model.selectedSnapshotID) { id in
                openFolders = []
                if let id {
                    if let day = versionDays.first(where: { !$0.opensFlat && $0.heads.contains { $0.id == id } }) {
                        expandedDays.insert(day.id)
                    }
                    model.loadRoot(id)
                }
            }
            hairline
            thinning
            VStack(alignment: .leading, spacing: 8) {
                TextField("Label", text: $model.labelText)
                    .textFieldStyle(.roundedBorder)
                Button(snapshotButtonTitle) {
                    if model.snapshotActive {
                        model.stopSnapshot()
                    } else {
                        model.takeSnapshot()
                    }
                }
                    .buttonStyle(ChronicleButtonStyle(kind: model.snapshotActive ? .danger : .primary))
                    .disabled((model.busy && !model.snapshotActive) || model.snapshotStopping)
            }
            .padding(12)
        }
        .background(Theme.panel)
    }

    private var browser: some View {
        VStack(spacing: 0) {
            HStack {
                Text("This version")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.muted)
                Spacer()
                TextField("Filter", text: $model.filter)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            ScrollViewReader { proxy in
                List(selection: $model.selectedPath) {
                    if filtering {
                        if model.searching {
                            Text("Searching…")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.muted)
                        } else {
                            SearchTree(nodes: model.searchTree)
                        }
                    } else if model.listing && model.rootEntries.isEmpty {
                        Text("Reading…")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.muted)
                    } else if model.rootFailed {
                        Text("This version could not be read.")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.muted)
                    } else {
                        VersionTree(rows: model.rootEntries, model: model, openFolders: $openFolders)
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .onChange(of: model.previewAnchor) { path in
                    guard let path else { return }
                    proxy.scrollTo(path, anchor: .center)
                }
            }
            detail
            restoreBar
        }
        .background(Theme.bg)
        .background(PreviewKeys(model: model, openFolders: openFolders, filtering: filtering).allowsHitTesting(false))
        .onChange(of: model.filter) { _ in model.scheduleSearch() }
    }

    private var filtering: Bool {
        !model.filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var detail: some View {
        HStack {
            if let row = model.selectedRow {
                Text(detailLine(row))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else if let path = model.folderDetailPath() {
                Text("\(path)  ·  folder")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                Text("Select a file or folder to see what this version kept.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.muted)
            }
            Spacer()
            if let progress = model.previewProgress {
                ProgressView(progress)
                    .progressViewStyle(.linear)
                    .frame(width: 90)
            }
            Button(previewButtonTitle) {
                model.togglePreview()
            }
            .controlSize(.small)
            .disabled(!model.previewSession && !model.canPreview)
            .help("Press Space to preview the saved version, and press Space again to close Quick Look. A large text file shows its first 256 KB. With Quick Look open, Up and Down move through this list. A text field still takes the space.")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.panel)
    }

    private var previewButtonTitle: String {
        if !model.previewSession { return "Preview" }
        if model.previewURL == nil { return "Cancel Preview" }
        return "Close Preview"
    }

    private var snapshotButtonTitle: String {
        if model.snapshotStopping { return "Stopping…" }
        if model.snapshotActive { return "Stop" }
        if model.busy { return "Working…" }
        return "Snapshot"
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if model.busy {
                ProgressView().controlSize(.small)
                Text(model.snapshotStopping || model.progressPath.isEmpty ? model.banner : model.progressPath)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else if !model.banner.isEmpty {
                Text(model.banner).lineLimit(3)
            } else {
                Text(model.idleLine).lineLimit(2).truncationMode(.middle)
            }
            Spacer()
        }
        .font(.system(size: 11))
        .foregroundStyle(Theme.muted)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Theme.panel)
    }

    private var thinning: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("THINNING")
                .font(.system(size: 9, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(Theme.muted)
            if !model.thinningReadable {
                Text("The thinning log could not be read.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            } else if model.thinningLog.removed == 0 {
                Text("Nothing logged yet. Earlier thinning is not included.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Since logging began")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Text(ThinningText.total(model.thinningLog))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if let latest = model.thinningLog.passes.first {
                    thinningPass(latest)
                }
                if model.thinningLog.passes.count > 1 {
                    DisclosureGroup(isExpanded: $thinningOpen) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(model.thinningLog.passes.dropFirst())) { pass in
                                    thinningPass(pass)
                                }
                            }
                        }
                        .frame(height: min(120, CGFloat(model.thinningLog.passes.count - 1) * 44))
                    } label: {
                        Text("Earlier")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.muted)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    private func thinningPass(_ pass: ThinningPass) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(TimeText.display(pass.at))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.text)
            Text(ThinText.sentence(
                names: ThinText.names(pass),
                freed: pass.freed,
                complete: pass.complete
            ))
            .font(.system(size: 10))
            .foregroundStyle(Theme.muted)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var versionDays: [VersionDay] {
        VersionDays.group(model.summaries)
    }

    private func expanded(_ id: String) -> Binding<Bool> {
        Binding(
            get: { expandedDays.contains(id) },
            set: { open in
                if open {
                    expandedDays.insert(id)
                } else {
                    expandedDays.remove(id)
                }
            }
        )
    }

    private func dayLabel(_ day: VersionDay) -> some View {
        HStack(spacing: 8) {
            Text(day.title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.text)
            Spacer(minLength: 4)
            Text("\(day.heads.count)")
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.muted)
        }
        .padding(.vertical, 2)
    }

    private func versionRows(_ day: VersionDay) -> some View {
        ForEach(day.heads) { head in
            versionRow(head, timeOnly: day.timeOnly)
                .tag(head.id)
                .contentShape(Rectangle())
                .onTapGesture {
                    model.selectedSnapshotID = head.id
                    model.loadRoot(head.id)
                }
        }
    }

    private func versionRow(_ head: SnapshotHead, timeOnly: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(versionWhen(head, timeOnly: timeOnly))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.text)
            Text(head.label.isEmpty ? Policy.reason(head.reason) : head.label)
                .font(.system(size: 11))
                .foregroundStyle(Theme.amber)
                .lineLimit(1)
            Text(versionDetail(head))
                .font(.system(size: 11))
                .foregroundStyle(head.stats.statusLine == nil ? Theme.muted : Theme.danger)
                .lineLimit(3)
        }
        .padding(.vertical, 4)
    }

    private func versionWhen(_ head: SnapshotHead, timeOnly: Bool) -> String {
        if timeOnly, let date = TimeText.parse(head.created) {
            return TimeText.clock(date)
        }
        return TimeText.display(head.created)
    }

    private var canRestoreFolder: Bool {
        !model.busy && model.selectedLibrary != nil && model.selectedSnapshotID != nil
    }

    private var restoreBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                putBackButton
                restoreFileButton
                Spacer(minLength: 8)
            }
            HStack(spacing: 8) {
                restoreVersionButton
                Spacer(minLength: 8)
            }
            HStack(spacing: 8) {
                restoreFolderButton
                Spacer(minLength: 8)
                deleteVersionButton
            }
        }
        .padding(12)
    }

    private var restoreVersionButton: some View {
        Button("Restore Version…") { model.restoreSelected() }
            .buttonStyle(ChronicleButtonStyle(kind: .primary))
            .disabled(model.busy || model.selectedSnapshotID == nil)
            .fixedSize()
    }

    private var putBackButton: some View {
        Button("Put Back") { model.putBackSelectedFile() }
            .buttonStyle(ChronicleButtonStyle(kind: .primary))
            .disabled(model.busy || model.selectedRow == nil || model.selectedRow?.kind == "dir" || model.selectedRow?.change == "removed" || model.selectedRow?.change == "unread")
            .fixedSize()
            .help("Put this file back in the watched folder. The saved copy is finished before the file there is replaced.")
    }

    private var restoreFileButton: some View {
        Button("Restore File…") { model.restoreSelectedFile() }
            .buttonStyle(ChronicleButtonStyle())
            .disabled(model.busy || model.selectedRow == nil || model.selectedRow?.kind == "dir" || model.selectedRow?.change == "removed" || model.selectedRow?.change == "unread")
            .fixedSize()
    }

    private var restoreFolderButton: some View {
        Button("Restore Folder…") { model.restoreSelectedDirectory() }
            .buttonStyle(ChronicleButtonStyle())
            .disabled(!canRestoreFolder)
            .fixedSize()
            .help("Pick a folder from this version. Folders that did not change are included.")
    }

    private var deleteVersionButton: some View {
        Button("Delete Version") { model.deleteSelectedSnapshot() }
            .buttonStyle(ChronicleButtonStyle(kind: .danger))
            .disabled(model.busy || model.selectedSnapshotID == nil)
            .fixedSize()
    }

    private func versionDetail(_ head: SnapshotHead) -> String {
        let stats = head.stats
        let glance = model.glances[head.id]
        let newBytes = glance?.newBytes ?? stats.newChunkBytes
        let quiet = glance?.quiet ?? (stats.newChunkBytes == 0 && stats.addedFiles == 0 && stats.changedFiles == 0 && stats.removedFiles == 0)
        let bytes: String
        if quiet {
            bytes = "Nothing new · \(ByteText.string(stats.logicalBytes)) in the folder"
        } else {
            bytes = "\(ByteText.string(newBytes)) new · a full copy is \(ByteText.string(stats.logicalBytes))"
        }
        if let status = stats.statusLine {
            return status + "\n" + bytes
        }
        return bytes
    }

    private func detailLine(_ row: BrowserRow) -> String {
        if row.kind == "dir" {
            if row.change == "same" && row.contents == "changed" {
                return "\(row.path)  ·  changed contents"
            }
            return "\(row.path)  ·  \(Self.word(row.change)) folder"
        }
        if row.change == "carried" {
            return "\(row.path)  ·  carried forward. Chronicle could not read the current file."
        }
        if row.change == "unread" {
            return "\(row.path)  ·  unreadable. This version does not have it."
        }
        return "\(row.path)  ·  \(Self.word(row.change))  ·  \(row.chunkCount) chunks  ·  \(ByteText.string(row.newBytes)) new since the previous version"
    }

    /// A folder that did not change has no SAME badge. A folder with changed contents says so before it is opened.
    /// A file that did not change still does.
    private static func badgeText(_ row: BrowserRow?) -> String {
        guard let row else { return "" }
        if row.kind == "dir" && row.change == "same" {
            return row.contents == "changed" ? badge("changed") : ""
        }
        return badge(row.change)
    }

    private static func badge(_ change: String) -> String {
        switch change {
        case "added": return "ADDED"
        case "changed": return "CHANGED"
        case "removed": return "GONE"
        case "carried": return "CARRIED"
        case "unread": return "UNREAD"
        default: return "SAME"
        }
    }

    private static func word(_ change: String) -> String {
        switch change {
        case "added": return "added"
        case "changed": return "changed"
        case "removed": return "gone since the previous version"
        case "carried": return "carried forward"
        case "unread": return "unreadable"
        default: return "unchanged"
        }
    }

    private static func badgeColor(_ row: BrowserRow?) -> Color {
        guard let row else { return Theme.muted }
        if row.kind == "dir" && row.change == "same" && row.contents == "changed" {
            return color("changed")
        }
        return color(row.change)
    }

    private static func color(_ change: String) -> Color {
        switch change {
        case "added": return Theme.green
        case "changed": return Theme.amber
        case "removed", "carried", "unread": return Theme.danger
        default: return Theme.muted
        }
    }

    private struct EntryLabel: View {
        let name: String
        let row: BrowserRow?
        let folder: Bool

        var body: some View {
            HStack(spacing: 8) {
                Text(ContentView.badgeText(row))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(ContentView.badgeColor(row))
                    .frame(width: 58, alignment: .leading)
                Text(name)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(trailing)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.muted)
            }
        }

        private var trailing: String {
            if folder { return row?.change == "removed" ? "gone" : "folder" }
            if row?.change == "removed" { return "gone" }
            return ByteText.string(row?.size ?? 0)
        }
    }

    /// One directory. Opening a folder reads that folder and nothing under it.
    private struct VersionTree: View {
        let rows: [BrowserRow]
        @ObservedObject var model: AppModel
        @Binding var openFolders: Set<String>

        var body: some View {
            ForEach(rows) { row in
                if row.kind == "dir" {
                    DisclosureGroup(isExpanded: expanded(row.path)) {
                        if let children = model.childEntries[row.path] {
                            VersionTree(rows: children, model: model, openFolders: $openFolders)
                        } else {
                            Text("Reading…")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.muted)
                                .onAppear { model.ensureDirectory(row.path) }
                        }
                    } label: {
                        EntryLabel(name: leaf(row.path), row: row, folder: true).tag(row.path)
                    }
                    .id(row.path)
                } else {
                    EntryLabel(name: leaf(row.path), row: row, folder: false).tag(row.path).id(row.path)
                }
            }
        }

        private func expanded(_ path: String) -> Binding<Bool> {
            Binding(
                get: { openFolders.contains(path) },
                set: { open in
                    if open {
                        openFolders.insert(path)
                        model.ensureDirectory(path)
                    } else {
                        openFolders.remove(path)
                    }
                }
            )
        }

        private func leaf(_ path: String) -> String {
            guard let slash = path.lastIndex(of: "/") else { return path }
            return String(path[path.index(after: slash)...])
        }
    }

    /// Search results stay open. They are already the matches, so folders are not read one by one.
    private struct SearchTree: View {
        let nodes: [FileTree.Node]

        var body: some View {
            ForEach(nodes) { node in
                if let children = node.children {
                    DisclosureGroup(isExpanded: .constant(true)) {
                        SearchTree(nodes: children)
                    } label: {
                        EntryLabel(name: node.name, row: node.row, folder: true).tag(node.path)
                    }
                    .id(node.path)
                } else {
                    EntryLabel(name: node.name, row: node.row, folder: false).tag(node.path).id(node.path)
                }
            }
        }
    }

    private func paneTitle<Trailing: View>(_ title: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.8)
                .foregroundStyle(Theme.muted)
            Spacer()
            trailing()
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 4)
    }

    private var hairline: some View {
        Rectangle().fill(Theme.border).frame(height: 1)
    }

    private var hairlineVertical: some View {
        Rectangle().fill(Theme.border).frame(width: 1)
    }
}

/// Space toggles Quick Look from the file list and from the Quick Look panel.
/// Up and Down move the file list only while that panel is key. The list keeps the arrows when Chronicle is key.
struct PreviewKeys: NSViewRepresentable {
    var model: AppModel
    var openFolders: Set<String>
    var filtering: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        context.coordinator.start()
        return ClickThrough()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.model = model
        context.coordinator.openFolders = openFolders
        context.coordinator.filtering = filtering
        let anchor = model.previewAnchor
        guard anchor != context.coordinator.revealed else { return }
        context.coordinator.revealed = anchor
        guard anchor != nil else { return }
        DispatchQueue.main.async { Self.scrollFileList() }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    /// The file list is the rightmost table in the Chronicle window.
    private static func scrollFileList() {
        guard let window = NSApp.windows.first(where: { $0.delegate is AppDelegate }),
              let table = rightmostTable(in: window.contentView) else { return }
        let row = table.selectedRow
        if row >= 0 { table.scrollRowToVisible(row) }
    }

    private static func rightmostTable(in view: NSView?) -> NSTableView? {
        guard let view else { return nil }
        var best: NSTableView?
        var bestX = -CGFloat.greatestFiniteMagnitude
        func walk(_ view: NSView) {
            if let table = view as? NSTableView {
                let edge = table.convert(table.bounds, to: nil).maxX
                if edge >= bestX {
                    bestX = edge
                    best = table
                }
            }
            for child in view.subviews { walk(child) }
        }
        walk(view)
        return best
    }

    final class Coordinator {
        var model: AppModel?
        var openFolders: Set<String> = []
        var filtering = false
        var revealed: String?
        private var monitor: Any?

        func start() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.handle(event) ?? event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let model else { return event }
            let window = event.window ?? NSApp.keyWindow
            let chronicle = window?.delegate is AppDelegate
            let quickLook = window.map(PreviewKeys.isQuickLook) ?? false
            let blocked: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
            let plain = event.modifierFlags.intersection(blocked).isEmpty
            if plain, let window {
                let action = PreviewKey.space(
                    isSpace: event.keyCode == 49 || event.charactersIgnoringModifiers == " ",
                    isRepeat: event.isARepeat,
                    chronicleIsKey: chronicle,
                    quickLookIsKey: quickLook,
                    editingText: PreviewKeys.isEditingText(in: window),
                    sheet: window.attachedSheet != nil,
                    previewOpen: model.previewOpen,
                    canPreview: model.canPreview
                )
                switch action {
                case .pass:
                    break
                case .drop:
                    return nil
                case .toggle:
                    model.togglePreview()
                    return nil
                }
            }
            guard model.previewOpen, quickLook, plain else { return event }
            guard event.keyCode == 125 || event.keyCode == 126 else { return event }
            let paths = filtering
                ? PreviewWalk.search(model.searchTree)
                : PreviewWalk.files(model.rootEntries, open: openFolders, children: model.childEntries)
            guard let next = PreviewWalk.step(paths, current: model.selectedPath, down: event.keyCode == 125) else {
                return nil
            }
            model.selectedPath = next
            model.previewAnchor = next
            return nil
        }
    }

    /// The shared Quick Look panel, including a private subclass whose name still says so.
    static func isQuickLook(_ window: NSWindow) -> Bool {
        let name = NSStringFromClass(type(of: window))
        if name.contains("QLPreview") || name.contains("QuickLook") { return true }
        if let cls = NSClassFromString("QLPreviewPanel"), window.isKind(of: cls) { return true }
        return false
    }

    /// A field editor, or a text field that has one. A label that is not being edited does not count.
    static func isEditingText(in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder else { return false }
        if let text = responder as? NSTextView { return text.isFieldEditor }
        if let field = responder as? NSTextField { return field.currentEditor() != nil }
        return false
    }
}

private final class ClickThrough: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
