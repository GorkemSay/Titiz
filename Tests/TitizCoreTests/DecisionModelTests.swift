import Foundation
import Testing
@testable import TitizCore

@Suite("Decision Model")
struct DecisionModelTests {
    private static let engine = TitizEngine()

    private func corrected(_ text: String) -> String {
        Self.engine.correct(text, mode: .character).correctedText
    }

    @Test("A separate question particle follows the vowels of the word before it")
    func questionParticles() {
        #expect(corrected("Bu klasör yaratılsın mi?") == "Bu klasör yaratılsın mı?")
        #expect(corrected("Bu klasör yaratılsın\u{00A0}mi?") == "Bu klasör yaratılsın\u{00A0}mı?")
        #expect(corrected("Filmi gördün mu?") == "Filmi gördün mü?")
        #expect(corrected("Eve gelir misiniz?") == "Eve gelir misiniz?")
        #expect(QuestionCliticSplitter.harmonizedParticle("misiniz", after: "açar") == "mısınız")
        #expect(QuestionCliticSplitter.harmonizedParticle("mi", after: "normal") == "mi")
        // The vowels do not settle these.
        #expect(QuestionCliticSplitter.harmonizedParticle("mi", after: "akıl") == nil)
        #expect(QuestionCliticSplitter.harmonizedParticle("mudur", after: "gördün") == nil)
        #expect(QuestionCliticSplitter.harmonizedParticle("masa", after: "açar") == nil)
    }

    @Test("English words stay without Turkish context or when the Turkish word is hardly used")
    func englishWordsStay() {
        for text in ["Turn on gun.", "Server is down."] {
            #expect(corrected(text) == text)
        }
        #expect(corrected("Asana üzerinden görev açtım.") == "Asana üzerinden görev açtım.")
    }

    @Test("Words that the dictionary lacks are restored from real text, known parts and known beginnings")
    func wordsMissingFromDictionary() {
        #expect(corrected("Yeni sensoru denedik.") == "Yeni sensörü denedik.")
        #expect(corrected("Fotograflar eszamanlaniyor.") == "Fotoğraflar eşzamanlanıyor.")
        #expect(corrected("Bu cihaz kurulusunuz tarafindan yonetiliyor.") == "Bu cihaz kuruluşunuz tarafından yönetiliyor.")
        for text in ["Dün Kusum ile konuştuk.", "Susumu dün geldi."] {
            #expect(corrected(text) == text)
        }
    }

    @Test("Çift Mod still splits a fused word that Karakter restored")
    func fusedWords() {
        let result = Self.engine.correct("Bu kotumu gorunuyor?", mode: .combined)
        #expect(result.correctedText == "Bu kötü mü görünüyor?")
    }

    @Test("The words around it decide which spelling is meant")
    func widerContext() {
        #expect(corrected("Yeni calisma arkadasimiz pazartesi gunu ise basliyor.").hasSuffix("günü işe başlıyor."))
        #expect(corrected("Hava guzel ise disari cikalim.") == "Hava güzel ise dışarı çıkalım.")
        #expect(corrected("Bu nasil oldu?") == "Bu nasıl oldu?")
        #expect(corrected("Kedim dun oldu.") == "Kedim dün öldü.")
        // Too little context to turn one common word into another.
        #expect(corrected("Dun oldu.") == "Dün oldu.")
    }

    @Test("An unknown name does not disturb the words beside it", arguments: ["Darci", "Zyqx", "Brkljac"])
    func unknownNeighbors(name: String) throws {
        let engine = TitizEngine()
        try engine.personalDictionaryStore.add(term: name)
        #expect(engine.correct("\(name) aksam geldi.", mode: .character).correctedText == "\(name) akşam geldi.")
    }

    @Test("Every decision reports evidence that matches the bundled model")
    func evidenceMatchesModel() {
        let reports = Self.engine.characterDecisions(in: "Bu is yarin aksam bitecek.")
        #expect(reports.contains { $0.typed == "is" && $0.best == "iş" && $0.applied && $0.location == 3 })
        #expect(reports.allSatisfy { $0.evidence.count == DecisionEvidence.names.count })
    }

    @Test("A model trained for other evidence is rejected")
    func mismatchedModel() {
        let data = Data(#"{"features":["x"],"threshold":0.7,"carefulThreshold":0.9,"bias":0,"linear":[1],"quadratic":[1]}"#.utf8)
        #expect(throws: CharacterEngineResourceError.self) { try DecisionModel(data: data) }
    }
}
