import Foundation
import Testing
@testable import TitizApp
@testable import TitizCore

@Suite("Storage Recovery")
struct StorageRecoveryTests {
    /// Runs `body` with a file in a fresh temporary directory, never the user's own data.
    private func withFile(_ name: String, _ content: String, _ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TitizRecoveryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(name)
        try Data(content.utf8).write(to: url)
        try body(url)
    }

    private func recovery(_ issue: StorageIssue?) throws -> (backup: URL, count: Int) {
        guard case let .recovered(backup, count) = try #require(issue) else {
            throw StorageError.wouldOverwriteUnreadableFile
        }
        return (backup, count)
    }

    private let goodEntry = """
    {"createdAt":"2026-01-01T10:00:00Z","id":"6E0F4F0B-7C47-4E0E-9C39-0E0E5C1E4C11","isCaseSensitive":false,"term":"Yeni Proje X"}
    """

    @Test("One invalid entry no longer discards the others, and the damaged file is backed up first")
    func invalidEntry() throws {
        let content = #"{"schemaVersion":"1.0.0","entries":[\#(goodEntry),{"id":"bad","term":"MaviKutu"},{"id":"x"}]}"#
        try withFile("personal_dictionary.json", content) { url in
            let store = PersonalDictionaryStore.open(at: url)
            #expect(store.entries.map(\.term) == ["Yeni Proje X", "MaviKutu"])
            #expect(store.entries.map(\.isCaseSensitive) == [false, true])

            let (backup, count) = try recovery(store.storageIssue)
            #expect(count == 2)
            #expect(try String(contentsOf: backup, encoding: .utf8) == content)

            // Adding a word keeps the recovered ones, and the next launch is clean again.
            try store.add(term: "Zapkod")
            let reopened = PersonalDictionaryStore.open(at: url)
            #expect(reopened.storageIssue == nil)
            #expect(reopened.entries.map(\.term) == ["Yeni Proje X", "MaviKutu", "Zapkod"])
        }
    }

    @Test("Entries are read from JSON broken by a hand edit or cut off in the middle")
    func brokenJSON() throws {
        let missingComma = #"{"entries":[{"term":"Çağla \"Ç\""} {"isCaseSensitive": false, "term" : "MaviKutu"}]}"#
        let truncated = #"{"entries":[\#(goodEntry),{"term":"MaviKutu"},{"term":"Yar"#
        for (content, terms) in [(missingComma, ["Çağla \"Ç\"", "MaviKutu"]), (truncated, ["Yeni Proje X", "MaviKutu"])] {
            try withFile("personal_dictionary.json", content) { url in
                let store = PersonalDictionaryStore.open(at: url)
                #expect(store.entries.map(\.term) == terms)
                let backup = try recovery(store.storageIssue).backup
                #expect(try String(contentsOf: backup, encoding: .utf8) == content)
            }
        }
    }

    @Test("An unreadable text still leaves a backup, and backups never replace each other")
    func hopelessFile() throws {
        try withFile("personal_dictionary.json", "not json") { url in
            let first = try recovery(PersonalDictionaryStore.open(at: url).storageIssue)
            #expect(first.count == 0)
            try Data("also not json".utf8).write(to: url)
            let second = try recovery(PersonalDictionaryStore.open(at: url).storageIssue)
            #expect(first.backup != second.backup)
            #expect(try String(contentsOf: first.backup, encoding: .utf8) == "not json")
            #expect(try String(contentsOf: second.backup, encoding: .utf8) == "also not json")
        }
    }

    @Test("A file that cannot be read is never overwritten")
    func inaccessibleFile() throws {
        try withFile("personal_dictionary.json", "secret") { url in
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
            let store = PersonalDictionaryStore.open(at: url)
            #expect(store.storageIssue == .inaccessible)
            #expect(throws: StorageError.wouldOverwriteUnreadableFile) { try store.add(term: "Zapkod") }
            #expect(store.entries.isEmpty)

            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            #expect(try String(contentsOf: url, encoding: .utf8) == "secret")
        }
    }

    @Test("Missing and valid files open without an issue")
    func healthyFiles() throws {
        try withFile("personal_dictionary.json", #"{"schemaVersion":"1.0.0","entries":[\#(goodEntry)]}"#) { url in
            let store = PersonalDictionaryStore.open(at: url)
            #expect(store.storageIssue == nil && store.entries.count == 1)
            let missing = url.deletingLastPathComponent().appendingPathComponent("missing.json")
            #expect(PersonalDictionaryStore.open(at: missing).storageIssue == nil)
            #expect(HistoryStore.open(at: missing).storageIssue == nil)
            let files = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            #expect(files == ["personal_dictionary.json"])
        }
    }

    @Test("A damaged history keeps its good entries; clearing it also deletes the backup")
    func damagedHistory() throws {
        try withFile("history.json", "") { url in
            let seed = HistoryStore(storageURL: url)
            try seed.record(originalText: "dun", correctedText: "dün", mode: .character, editCount: 1, elapsedMilliseconds: 1)
            let damaged = try String(contentsOf: url, encoding: .utf8)
                .replacingOccurrences(of: "\"entries\" : [", with: "\"entries\" : [ {\"id\": 5},")
            try Data(damaged.utf8).write(to: url)

            let store = HistoryStore.open(at: url)
            #expect(store.entries.map(\.correctedText) == ["dün"])
            let (backup, count) = try recovery(store.storageIssue)
            #expect(count == 1)
            #expect(FileManager.default.fileExists(atPath: backup.path))

            try store.clear()
            #expect(!FileManager.default.fileExists(atPath: backup.path))
        }
    }

    @MainActor
    @Test("The app warns about a damaged dictionary until dismissed")
    func appWarning() throws {
        try withFile("personal_dictionary.json", #"{"entries":[{"term":"MaviKutu"}]}"#) { url in
            let state = TitizAppState(
                engine: TitizEngine(personalDictionaryStore: .open(at: url)),
                historyStore: HistoryStore()
            )
            let warning = try #require(state.storageWarnings.first)
            #expect(state.storageWarnings.count == 1)
            #expect(warning.message == "Kişisel Sözlük dosyası bozulmuş. 1 kayıt kurtarıldı; eski dosyanın yedeği saklandı.")
            #expect(warning.backup != nil)
            #expect(state.personalEntries.map(\.term) == ["MaviKutu"])

            state.text = "Merhaba"
            state.runCorrection()
            #expect(state.storageWarnings == [warning])
            state.dismissStorageWarning(warning)
            #expect(state.storageWarnings.isEmpty)
        }
    }
}
