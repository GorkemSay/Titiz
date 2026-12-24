import Foundation
import Testing
@testable import TitizCore

@Suite("Passage and Letter Models")
struct PassageAndLetterTests {
    private static let engine = TitizEngine()

    private func corrected(_ text: String) -> String {
        Self.engine.correct(text, mode: .character).correctedText
    }

    @Test("Suffixes after unlisted names follow the pronunciation")
    func suffixesAfterNames() {
        #expect(corrected("Rihanna'nin konseri ve Sartre'in kitabi cok guzel.")
            == "Rihanna'nın konseri ve Sartre'ın kitabı çok güzel.")
    }

    @Test("Suffixes after protected foreign names stay as typed")
    func suffixesAfterProtectedNames() {
        #expect(corrected("Apple'in yeni telefonu, GitHub'in sayfasi.")
            == "Apple'in yeni telefonu, GitHub'in sayfası.")
    }

    @Test("Turkish names that no list has are restored in Turkish text")
    func unlistedTurkishNames() {
        #expect(corrected("Kaptanpasa Mahallesi'nde yeni bir park acildi.")
            == "Kaptanpaşa Mahallesi'nde yeni bir park açıldı.")
        #expect(corrected("Iran ile yapilan maci kazandik.") == "İran ile yapılan maçı kazandık.")
    }

    @Test("Names and words stay in a passage in another language")
    func foreignPassage() {
        let text = "Kirk Douglas was a great actor. On Monday he met Mijatovic in Dis."
        #expect(corrected(text) == text)
    }

    @Test("The letter model spells unknown words by their letters and keeps typed Turkish characters")
    func letterModel() throws {
        let model = try LetterModel.loadBundled()
        #expect(model.likelySpellings(of: "Kibritoglu", count: 1) == ["Kibritoğlu"])
        let spellings = model.likelySpellings(of: "Kıbrıslioglu", count: 8).map(Array.init)
        #expect(spellings.count == 8 && spellings.allSatisfy { $0[1] == "ı" && $0[4] == "ı" })
        #expect(model.score(of: "Kibritoğlu") > model.score(of: "Kibritoglu"))
        #expect(model.likelySpellings(of: "", count: 1) == [""])
        #expect(model.likelySpellings(of: "nakarat", count: 3) == ["nakarat"])
    }

    @Test("A damaged weight file is rejected")
    func damagedWeights() {
        for data in [Data(), Data("TZLT".utf8), Data("XXXX".utf8) + Data(count: 60)] {
            #expect(throws: CharacterEngineResourceError.self) {
                try HashedWeights(data: data, magic: "TZLT", name: "letter_model")
            }
        }
    }

    @Test("Passage evidence tells headings, names and languages apart")
    func passageEvidence() throws {
        func evidence(_ text: String, word: String) throws -> [String: Double] {
            let tokens = StructuralLexer.tokenize(TextNormalizer.normalize(text))
            let index = try #require(tokens.firstIndex { $0.stemText == word })
            let passage = PassageEvidence(tokens: tokens) { _ in .turkish }
            return Dictionary(uniqueKeysWithValues: zip(PassageEvidence.names, passage.values(at: index)))
        }
        let name = try evidence("Dün Kaya geldi. Bugün Kaya gitti.", word: "Kaya")
        #expect(name["usedAsName"] == 1)
        #expect(name["previousIsCapitalized"] == 1)
        #expect(name["nextIsCapitalized"] == 0)
        #expect(try #require(name["passageLanguage"]) > 1)
        #expect(try evidence("Kaya düştü. Büyük bir kaya vardı.", word: "Kaya")["usedAsName"] == -1)
        let heading = try evidence("Yeni Sezon Takı", word: "Sezon")
        #expect(try #require(heading["capitalizedLine"]) == 0.5)
    }
}
