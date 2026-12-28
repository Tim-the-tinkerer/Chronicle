import Foundation

enum AppInfo {
    static let name = "Chronicle"
    static let version = "1.0.66"
    static let build = "67"
    static let bundleID = "com.tim.chronicle"
    static let format = "CHRONICLE/1"
    static let tagline = "A personal time machine"
    static let author = "Tim-the-tinkerer"
    static let github = "https://github.com/Tim-the-tinkerer"
}

/// Copy for the menu-bar Help item and the window Help menu. The same text is shown from both.
enum MenuHelp {
    static let statusTitle = "Help"
    static let menuTitle = "Help"
    static let itemTitle = "Chronicle Help"
    static let text = """
    Chronicle watches a folder and keeps a version when it changes. Each version stores only what changed.

    The watched folder is only read. Snapshots are stored on an external drive. A network share is a separate choice.

    Closing the window leaves Chronicle in the menu bar. The schedule keeps running. Quit is in that menu. Close does not quit.

    Select a saved file and press Space or click Preview to see it in Quick Look. Press Space again to close it. Up and Down move through the list while Quick Look stays open. A text file larger than 256 KB shows its first 256 KB. A text field still takes Space. The watched file stays untouched.

    Take Snapshot saves a version now. Stop Snapshot ends that snapshot before the version is saved. Restore writes a new copy. A restore does not replace a folder with a file. Put Back saves edits since the last version first, then writes one file back into the watched folder, and replaces that file only after the saved copy is complete.
    """
}
