import AppKit

/// Which top-level directories stay in a history that is already on the list.
/// A checked row is in this history. Clearing one leaves that directory out of the next snapshot.
/// Cancel leaves the history unchanged. Usual names are not listed.
final class WatchedFoldersPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSWindowDelegate {
    private let directories: [String]
    private let previous: [String]
    private var shown: [String]
    private var included: Set<String>
    private var confirmed = false

    private let window: NSWindow
    private let table = NSTableView()
    private let search = NSSearchField()
    private let count = NSTextField(labelWithString: "")
    private let empty = NSTextField(labelWithString: "Nothing matches.")

    init(historyName: String, directories: [String], included: Set<String>, previous: [String]) {
        self.directories = directories
        self.previous = previous
        self.included = included
        shown = directories
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init()
        window.title = "Folders in \(historyName)"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = Theme.windowBackground
        window.minSize = NSSize(width: 420, height: 360)
        window.isReleasedWhenClosed = false
        window.level = .modalPanel
        window.delegate = self
        build()
    }

    /// The skip list to store, or nil when the user cancels. Cancel does not change the history.
    func run() -> [String]? {
        apply(query: "")
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(search)
        table.sizeLastColumnToFit()
        NSApp.runModal(for: window)
        window.orderOut(nil)
        guard confirmed else { return nil }
        return FolderSetup.membershipSkip(included: included, directories: directories, previous: previous)
    }

    private func build() {
        guard let content = window.contentView else { return }
        let message = NSTextField(wrappingLabelWithString: "These are the folders directly inside this one. Check a folder to keep it in this history. Clear one to leave it out of the next snapshot. Older versions still have it. The history stays on the list. A usual name that is already left out stays left out.")
        message.font = .systemFont(ofSize: 12)
        message.textColor = .secondaryLabelColor
        message.maximumNumberOfLines = 6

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

        empty.stringValue = directories.isEmpty ? "Nothing to change." : "Nothing matches."
        empty.font = .systemFont(ofSize: 12)
        empty.textColor = .secondaryLabelColor
        empty.isHidden = true

        let done = NSButton(title: "Done", target: self, action: #selector(confirm(_:)))
        done.bezelStyle = .rounded
        done.keyEquivalent = "\r"

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"

        for view in [message, search, count, scroll, empty, cancel, done] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            message.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            message.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            message.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),

            search.topAnchor.constraint(equalTo: message.bottomAnchor, constant: 12),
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
            done.centerYAnchor.constraint(equalTo: cancel.centerYAnchor),
            done.trailingAnchor.constraint(equalTo: message.trailingAnchor),
            cancel.trailingAnchor.constraint(equalTo: done.leadingAnchor, constant: -8),
        ])
    }

    private func apply(query: String) {
        shown = FolderSetup.matching(directories, query: query)
        table.reloadData()
        empty.isHidden = !shown.isEmpty
        updateCount()
    }

    private func updateCount() {
        let watching = directories.filter { included.contains($0) }.count
        let base: String
        if directories.isEmpty {
            count.stringValue = "No folders"
            return
        } else if shown.count == directories.count {
            base = directories.count == 1 ? "1 folder" : "\(directories.count) folders"
        } else {
            base = "\(shown.count) of \(directories.count)"
        }
        if watching == 1 {
            count.stringValue = base + " · 1 in this history"
        } else {
            count.stringValue = base + " · \(watching) in this history"
        }
    }

    @objc private func toggle(_ sender: NSButton) {
        let row = table.row(for: sender)
        guard row >= 0, row < shown.count else { return }
        let name = shown[row]
        if included.contains(name) {
            included.remove(name)
            sender.state = .off
        } else {
            included.insert(name)
            sender.state = .on
        }
        updateCount()
    }

    @objc private func confirm(_ sender: Any?) {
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
        button.state = included.contains(name) ? .on : .off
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
