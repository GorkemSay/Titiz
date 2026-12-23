import Foundation

/// What happened when a persisted file could not be loaded normally.
public enum StorageIssue: Sendable, Equatable {
    /// The file was damaged. It was copied to `backup` before anything was written, and `recoveredCount`
    /// entries could still be read from it.
    case recovered(backup: URL, recoveredCount: Int)
    /// The file could not be read or backed up. It is left alone, so changes cannot be saved.
    case inaccessible
}

public enum StorageError: Error, Equatable {
    /// Saving is refused because it would overwrite a file that could not be read or backed up.
    case wouldOverwriteUnreadableFile
}

/// Backup handling shared by the Personal Dictionary and history stores.
enum StorageRecovery {
    private static let backupMarker = ".unreadable-"

    /// Copies `url` next to itself as `<name>.unreadable-<timestamp>.json` and returns the copy.
    static func backUp(_ url: URL, now: Date = Date()) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"

        let base = url.deletingPathExtension().lastPathComponent + backupMarker + formatter.string(from: now)
        let directory = url.deletingLastPathComponent()
        var backup = directory.appendingPathComponent("\(base).\(url.pathExtension)")
        var copy = 2
        while FileManager.default.fileExists(atPath: backup.path) {
            backup = directory.appendingPathComponent("\(base)-\(copy).\(url.pathExtension)")
            copy += 1
        }
        try FileManager.default.copyItem(at: url, to: backup)
        return backup
    }

    /// Deletes every backup that `backUp(_:)` made of `url`.
    static func removeBackups(of url: URL) throws {
        let prefix = url.deletingPathExtension().lastPathComponent + backupMarker
        let directory = url.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where file.lastPathComponent.hasPrefix(prefix) && file.pathExtension == url.pathExtension {
            try FileManager.default.removeItem(at: file)
        }
    }
}

/// Decodes to `nil` instead of failing, so one damaged element does not discard a whole list.
struct LossyElement<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}
