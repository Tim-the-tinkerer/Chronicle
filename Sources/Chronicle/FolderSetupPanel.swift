import AppKit

/// App-modal checklist of the folders and hidden files directly inside the one being added.
/// In the home folder, hidden folders and hidden files start checked. It returns before the first snapshot starts. Cancel adds nothing.
final class FolderSetupPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSWindowDelegate {
    private let folders: [String]
    private let folderCount: Int
    private let fileCount: Int
    private let homeRoot: Bool
    private let diskName: String
    private var shown: [String]
    private var excluded: Set<String>
    private var confirmed = false
    private var chosenName = ""
    private var chosenChunk = ChunkParams.standard

    private let window: NSWindow
    private let nameField = NSTextField(string: "")
    private let chunks = NSSegmentedControl()
    private let table = NSTableView()
    private let search = NSSearchField()
    private let count = NSTextField(labelWithString: "")
    private let empty = NSTextField(labelWithString: "No folder matches.")
    private let startButton = NSButton()

    init(folderName: String, diskName: String, source: URL) {
        let listing = FolderSetup.folders(in: source)
        folders = FolderSetup.checklist(listing)
        folderCount = listing.names.count
        fileCount = listing.files.count
        let atHome = FolderSetup.isHomeRoot(source)
        homeRoot = atHome
        self.diskName = diskName
        shown = folders
        excluded = FolderSetup.initialExcluded(listing, homeRoot: atHome)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 572),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init()
        window.title = "Set up \(folderName)"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = Theme.windowBackground
        window.minSize = NSSize(width: 420, height: 420)
        window.isReleasedWhenClosed = false
        window.level = .modalPanel
        window.delegate = self
        nameField.stringValue = diskName
        nameField.placeholderString = diskName
        nameField.font = .systemFont(ofSize: 13)
        nameField.delegate = self
        nameField.cell?.usesSingleLineMode = true
        nameField.cell?.wraps = false
        nameField.cell?.isScrollable = true
        chunks.segmentCount = 2
        chunks.setLabel("8 / 32 / 128 KB", forSegment: 0)
        chunks.setLabel("16 / 64 / 256 KB", forSegment: 1)
        chunks.selectedSegment = 0
        chunks.trackingMode = .selectOne
        chunks.segmentStyle = .rounded
        chunks.font = .systemFont(ofSize: 12)
        build(unreadable: listing.unreadable, homeRoot: homeRoot)
    }

    /// The name, chunk size, and skip list, or nil when the user cancels. Cancel does not add the folder.
    func run() -> FolderSetup.Result? {
        apply(query: "")
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(nameField)
        nameField.selectText(nil)
        table.sizeLastColumnToFit()
        NSApp.runModal(for: window)
        window.orderOut(nil)
        guard confirmed else { return nil }
        return FolderSetup.result(
            typedName: chosenName,
            diskName: diskName,
            folders: folders,
            excluded: excluded,
            chunk: chosenChunk
        )
    }

    private func build(unreadable: Bool, homeRoot: Bool) {
        guard let content = window.contentView else { return }
        let text = unreadable
            ? "Chronicle could not list the folders here. The usual names will still be left out. The first snapshot starts when you continue."
            : homeRoot
            ? "These are the folders and hidden files directly inside your home folder. Hidden folders and hidden files start left out. That is only for this folder. A checked name is only that top-level folder or file. The same name deeper inside is still kept. The usual names stay left out wherever they appear, unless you clear that name."
            : "These are the folders directly inside this one, including names that start with a dot, and the hidden files here. Check one to leave that folder or that file out. A folder with the same name deeper inside is still kept. A checked file is only that top-level file. The usual names stay left out wherever they appear, unless you clear that name."
        let message = NSTextField(wrappingLabelWithString: text)
        message.font = .systemFont(ofSize: 12)
        message.textColor = .secondaryLabelColor
        message.maximumNumberOfLines = 6

        let nameLabel = NSTextField(labelWithString: "Name")
        nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
        nameLabel.setContentHuggingPriority(.required, for: .horizontal)
        nameLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let chunkLabel = NSTextField(labelWithString: "Chunks")
        chunkLabel.font = .systemFont(ofSize: 13, weight: .medium)
        chunkLabel.setContentHuggingPriority(.required, for: .horizontal)
        chunkLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let chunkNote = NSTextField(labelWithString: "Minimum, average, and maximum. Chosen once for this folder.")
        chunkNote.font = .systemFont(ofSize: 11)
        chunkNote.textColor = .secondaryLabelColor

        search.placeholderString = "Filter"
        search.delegate = self

        count.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        count.textColor = .secondaryLabelColor
        count.alignment = .right
        count.setContentHuggingPriority(.required, for: .horizontal)
        count.setContentCompressionResistancePriority(.required, for: .horizontal)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        table.selectionHighlightStyle = .none
        table.rowHeight = 24
        table.backgroundColor = NSColor(srgbRed: 0.10, green: 0.105, blue: 0.12, alpha: 1)
        table.usesAlternatingRowBackgroundColors = true

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = table
        scroll.borderType = .bezelBorder

        empty.stringValue = folders.isEmpty ? "Nothing to leave out." : "Nothing matches."
        empty.font = .systemFont(ofSize: 12)
        empty.textColor = .secondaryLabelColor
        empty.isHidden = true

        startButton.title = "Start Snapshot"
        startButton.bezelStyle = .rounded
        startButton.keyEquivalent = "\r"
        startButton.target = self
        startButton.action = #selector(confirm(_:))

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"

        for view in [message, nameLabel, nameField, chunkLabel, chunks, chunkNote, search, count, scroll, empty, cancel, startButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            message.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            message.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            message.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),

            nameLabel.topAnchor.constraint(equalTo: message.bottomAnchor, constant: 14),
            nameLabel.leadingAnchor.constraint(equalTo: message.leadingAnchor),
            nameField.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
            nameField.leadingAnchor.constraint(equalTo: nameLabel.trailingAnchor, constant: 8),
            nameField.trailingAnchor.constraint(equalTo: message.trailingAnchor),

            chunkLabel.topAnchor.constraint(equalTo: nameField.bottomAnchor, constant: 14),
            chunkLabel.leadingAnchor.constraint(equalTo: message.leadingAnchor),
            chunks.centerYAnchor.constraint(equalTo: chunkLabel.centerYAnchor),
            chunks.leadingAnchor.constraint(equalTo: nameField.leadingAnchor),
            chunks.trailingAnchor.constraint(equalTo: message.trailingAnchor),

            chunkNote.topAnchor.constraint(equalTo: chunks.bottomAnchor, constant: 4),
            chunkNote.leadingAnchor.constraint(equalTo: message.leadingAnchor),
            chunkNote.trailingAnchor.constraint(equalTo: message.trailingAnchor),

            search.topAnchor.constraint(equalTo: chunkNote.bottomAnchor, constant: 12),
            search.leadingAnchor.constraint(equalTo: message.leadingAnchor),
            count.centerYAnchor.constraint(equalTo: search.centerYAnchor),
            count.leadingAnchor.constraint(equalTo: search.trailingAnchor, constant: 8),
            count.trailingAnchor.constraint(equalTo: message.trailingAnchor),

            scroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: message.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: message.trailingAnchor),

            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),

            cancel.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 12),
            cancel.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            startButton.centerYAnchor.constraint(equalTo: cancel.centerYAnchor),
            startButton.trailingAnchor.constraint(equalTo: message.trailingAnchor),
            cancel.trailingAnchor.constraint(equalTo: startButton.leadingAnchor, constant: -8),
        ])
    }

    private func apply(query: String) {
        shown = FolderSetup.matching(folders, query: query)
        table.reloadData()
        empty.isHidden = !shown.isEmpty
        updateCount()
    }

    private func updateCount() {
        let base: String
        if shown.count == folders.count {
            base = inventory()
        } else {
            base = "\(shown.count) of \(folders.count)"
        }
        if excluded.isEmpty {
            count.stringValue = base
        } else if excluded.count == 1 {
            count.stringValue = base + " · 1 left out"
        } else {
            count.stringValue = base + " · \(excluded.count) left out"
        }
    }

    private func inventory() -> String {
        if fileCount == 0 {
            return folderCount == 1 ? "1 folder" : "\(folderCount) folders"
        }
        if folderCount == 0 {
            return fileCount == 1 ? "1 file" : "\(fileCount) files"
        }
        let foldersPart = folderCount == 1 ? "1 folder" : "\(folderCount) folders"
        let filesPart = fileCount == 1 ? "1 file" : "\(fileCount) files"
        return "\(foldersPart), \(filesPart)"
    }

    @objc private func toggle(_ sender: NSButton) {
        let row = table.row(for: sender)
        guard row >= 0, row < shown.count else { return }
        let name = shown[row]
        if excluded.contains(name) {
            excluded.remove(name)
            sender.state = .off
        } else {
            excluded.insert(name)
            sender.state = .on
        }
        updateCount()
    }

    @objc private func confirm(_ sender: Any?) {
        if let editor = nameField.currentEditor() as? NSTextView {
            chosenName = editor.string
        } else {
            chosenName = nameField.stringValue
        }
        chosenChunk = chunks.selectedSegment == 1 ? .larger : .standard
        confirmed = true
        NSApp.stopModal()
    }

    @objc private func cancel(_ sender: Any?) {
        confirmed = false
        NSApp.stopModal()
    }

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as AnyObject?) === search else { return }
        apply(query: search.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            confirm(control)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancel(control)
            return true
        }
        return false
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        shown.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("name")
        let button: NSButton
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? NSButton {
            button = reused
        } else {
            button = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggle(_:)))
            button.identifier = identifier
            button.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            button.lineBreakMode = .byTruncatingMiddle
        }
        let name = shown[row]
        button.title = name
        button.state = excluded.contains(name) ? .on : .off
        return button
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        cancel(sender)
        return false
    }

    func windowDidResize(_ notification: Notification) {
        table.sizeLastColumnToFit()
    }
}
