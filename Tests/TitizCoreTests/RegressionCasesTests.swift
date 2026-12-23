import Foundation
import Testing
@testable import TitizCore

/// Ratchet over `Datasets/regression_cases.json`: passing cases must keep passing, and a case marked
/// `knownFailure` must be flipped as soon as a fix makes it pass, so progress is always recorded.
@Suite("Regression Cases")
struct RegressionCasesTests {
    struct Case: Decodable, Sendable {
        let id: String
        let step: Int
        let mode: CorrectionMode
        let input: String
        let expected: String
        let knownFailure: Bool
    }

    private static func loadCases() throws -> [Case] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Datasets/regression_cases.json")
        return try JSONDecoder().decode([Case].self, from: Data(contentsOf: url))
    }

    @Test("Regression cases match their recorded status")
    func casesMatchRecordedStatus() throws {
        let cases = try Self.loadCases()
        #expect(!cases.isEmpty)
        #expect(Set(cases.map(\.id)).count == cases.count)

        let engine = TitizEngine()
        for testCase in cases {
            let actual = engine.correct(testCase.input, mode: testCase.mode).correctedText
            if testCase.knownFailure {
                #expect(
                    actual != testCase.expected,
                    "\(testCase.id) now passes: set knownFailure to false in regression_cases.json"
                )
            } else {
                #expect(actual == testCase.expected, "\(testCase.id) regressed")
            }
        }
    }
}
