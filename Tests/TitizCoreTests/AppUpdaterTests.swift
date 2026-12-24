import Foundation
import Testing
@testable import TitizApp
@testable import TitizCore

@Suite("Update Check")
struct AppUpdaterTests {
    private let current = SemanticVersion(major: 1, minor: 2, patch: 0)

    private func release(tag: String, page: String, draft: Bool = false) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["tag_name": tag, "html_url": page, "draft": draft])
    }

    @Test("A newer release offers its own page")
    func newerRelease() throws {
        let page = "https://github.com/GorkemSay/Titiz/releases/tag/v1.2.1"
        let update = try AppUpdater.newerRelease(in: release(tag: "v1.2.1", page: page), than: current)
        #expect(update?.version == SemanticVersion(major: 1, minor: 2, patch: 1))
        #expect(update?.releasePageURL.absoluteString == page)
    }

    @Test("The same or an older release is not offered", arguments: ["v1.2.0", "v1.1.9"])
    func notNewer(tag: String) throws {
        let data = try release(tag: tag, page: "https://github.com/GorkemSay/Titiz/releases/tag/\(tag)")
        let update = try AppUpdater.newerRelease(in: data, than: current)
        #expect(update == nil)
    }

    @Test("Any page outside this project's releases is replaced by the releases page", arguments: [
        "https://example.com/GorkemSay/Titiz/releases/tag/v9.0.0",
        "https://github.com.example.com/GorkemSay/Titiz/releases/tag/v9.0.0",
        "https://github.com@example.com/GorkemSay/Titiz/releases/tag/v9.0.0",
        "https://github.com/someone/Titiz/releases/tag/v9.0.0",
        "https://github.com/GorkemSay/Titiz/releases/../../../someone/x",
        "http://github.com/GorkemSay/Titiz/releases/tag/v9.0.0",
        "file:///Applications/Titiz.app",
        ""
    ])
    func foreignPage(page: String) throws {
        let update = try AppUpdater.newerRelease(in: release(tag: "v9.0.0", page: page), than: current)
        #expect(update?.releasePageURL == AppUpdater.releasesPageURL)
    }

    @Test("Drafts and unreadable answers are reported as errors")
    func invalidAnswers() throws {
        let page = "https://github.com/GorkemSay/Titiz/releases/tag/v9.0.0"
        let answers = [
            try release(tag: "v9.0.0", page: page, draft: true),
            try release(tag: "latest", page: page),
            Data("{}".utf8)
        ]
        for data in answers {
            #expect(throws: AppUpdateError.self) { try AppUpdater.newerRelease(in: data, than: current) }
        }
    }
}
