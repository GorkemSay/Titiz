import Foundation
import TitizCore

struct AvailableUpdate: Equatable, Sendable {
    let version: SemanticVersion
    let releasePageURL: URL
}

enum AppUpdateState: Equatable {
    case idle
    case checking
    case upToDate(currentVersion: String)
    case available(AvailableUpdate)
    case failed(String)
}

enum AppUpdateError: LocalizedError {
    case networkUnavailable
    case rateLimited
    case httpStatus(Int)
    case invalidReleasePayload

    var errorDescription: String? {
        switch self {
        case .networkUnavailable:
            return "İnternet bağlantısı kurulamadı."
        case .rateLimited:
            return "GitHub API istek sınırına ulaşıldı; lütfen biraz sonra tekrar deneyin."
        case let .httpStatus(code):
            return "Güncelleme sunucusundan beklenmeyen yanıt alındı (HTTP \(code))."
        case .invalidReleasePayload:
            return "Sürüm bilgisi okunamadı."
        }
    }
}

/// Privacy-preserving, user-initiated check for a newer version on GitHub Releases.
/// Never downloads or installs anything: the user gets new versions from the release page.
/// Makes zero network calls on launch or during proofreading; only runs when requested from Settings.
enum AppUpdater {
    static let latestReleaseURL = URL(string: "https://api.github.com/repos/GorkemSay/Titiz/releases/latest")!
    static let releasesPageURL = URL(string: "https://github.com/GorkemSay/Titiz/releases")!

    private struct GitHubReleasePayload: Decodable {
        let tagName: String
        let htmlURL: String
        let draft: Bool

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
            case draft
        }
    }

    static var currentVersionString: String {
        if let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            let trimmed = short.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return "1.2.0"
    }

    static var currentVersion: SemanticVersion {
        SemanticVersion(parsing: currentVersionString) ?? SemanticVersion(major: 1, minor: 0, patch: 0)
    }

    /// Only pages below this project's own releases may be opened.
    static func isReleasePage(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https"
            && url.host?.lowercased() == "github.com"
            && url.user == nil
            && url.port == nil
            && url.path.lowercased().hasPrefix(releasesPageURL.path.lowercased() + "/")
            && !url.pathComponents.contains("..")
    }

    /// Checks GitHub Releases API for a newer version than `currentVersion`.
    /// Returns `nil` when up to date or no release has been published yet (`HTTP 404`).
    static func fetchLatestUpdate(
        currentVersion: SemanticVersion = currentVersion,
        session: URLSession = .shared
    ) async throws -> AvailableUpdate? {
        var request = URLRequest(
            url: latestReleaseURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 12
        )
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Titiz-macOS/\(currentVersion.description)", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let urlError as URLError {
            if urlError.code == .cancelled { throw CancellationError() }
            throw AppUpdateError.networkUnavailable
        }

        guard let http = response as? HTTPURLResponse else {
            throw AppUpdateError.invalidReleasePayload
        }

        switch http.statusCode {
        case 200:
            break
        case 404:
            // Repository has not published a GitHub Release yet; report cleanly as up to date.
            return nil
        case 403:
            throw AppUpdateError.rateLimited
        default:
            throw AppUpdateError.httpStatus(http.statusCode)
        }

        return try newerRelease(in: data, than: currentVersion)
    }

    /// Reads a GitHub release description; `nil` when it is not newer than `currentVersion`.
    static func newerRelease(in data: Data, than currentVersion: SemanticVersion) throws -> AvailableUpdate? {
        guard let payload = try? JSONDecoder().decode(GitHubReleasePayload.self, from: data),
              !payload.draft,
              let latestVersion = SemanticVersion(parsing: payload.tagName) else {
            throw AppUpdateError.invalidReleasePayload
        }

        guard latestVersion > currentVersion else {
            return nil
        }

        let page = URL(string: payload.htmlURL).flatMap { isReleasePage($0) ? $0 : nil }
        return AvailableUpdate(version: latestVersion, releasePageURL: page ?? releasesPageURL)
    }
}
