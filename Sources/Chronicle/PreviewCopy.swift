import Foundation

/// One private directory per request. Only this object owns its lifetime.
final class PreviewCopy {
    let directory: URL
    let progress = Progress(totalUnitCount: 100)

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Chronicle-preview-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    func discard() {
        progress.cancel()
        try? FileManager.default.removeItem(at: directory)
    }
}
