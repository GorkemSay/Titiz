import Foundation
import Testing
@testable import TitizCore

@Suite("CharacterEngine & Disambiguator")
struct CharacterEngineTests {
    private static let engine = TitizEngine(resources: .shared)

    @Test("GPAScorer loads all 6 decision lists and preserves one-way polarity")
    func gpaScorerPolarityAndOneWay() {
        let gpa = TitizResources.shared.gpaScorer

        #expect(gpa.patternCount(for: "c") == 2547)
        #expect(gpa.patternCount(for: "g") == 752)
        #expect(gpa.patternCount(for: "i") == 2953)
        #expect(gpa.patternCount(for: "o") == 1621)
        #expect(gpa.patternCount(for: "s") == 3198)
        #expect(gpa.patternCount(for: "u") == 2394)

        // Check uppercase I vs İ polarity: Istanbul -> İstanbul, Isparta -> Isparta
        let istanbulSentence = "Istanbul guzel bir sehir."
        let istRange = istanbulSentence.range(of: "Istanbul")!
        #expect(gpa.oneWayPredictedWord(for: "Istanbul", inSentence: istanbulSentence, wordRange: istRange) == "İstanbul")

        let ispartaSentence = "Isparta gulu meshurdur."
        let ispRange = ispartaSentence.range(of: "Isparta")!
        #expect(gpa.oneWayPredictedWord(for: "Isparta", inSentence: ispartaSentence, wordRange: ispRange) == "Isparta")

        // Strict one-way guarantee: existing Turkish diacritics are never evaluated or stripped
        let mixed = "çıkacagim"
        let mixedPreds = gpa.predictions(for: mixed, inSentence: mixed, wordRange: mixed.startIndex..<mixed.endIndex)
        #expect(mixedPreds.allSatisfy { indexPred in
            let chars = Array(mixed)
            return "cgiouCGIOSU".contains(chars[indexPred.index])
        })
        #expect(!mixedPreds.contains { $0.index == 0 || $0.index == 1 })
    }

    @Test("EnglishWordlist loads 30k-50k words with clean English vs Turkish boundaries")
    func englishWordlistChecks() {
        let en = TitizResources.shared.englishWordlist
        #expect((30_000...50_000).contains(en.count))

        for english in ["driver", "feedback", "search", "is", "on", "son", "can", "gun", "basin", "us", "of", "swift", "apple"] {
            #expect(en.contains(english), "Expected EnglishWordlist to contain '\(english)'")
        }

        for turkishOnly in ["disari", "cikacagim", "icin", "cocuklar", "yagmur", "cok", "bugun", "cunku"] {
            #expect(!en.contains(turkishOnly), "Turkish-only word '\(turkishOnly)' must not be in EnglishWordlist")
        }
    }

    @Test("TurkishFrequencyTable ranks Turkish minimal pairs and collocations accurately")
    func frequencyTableRanking() {
        let freq = TitizResources.shared.frequencyTable
        #expect(freq.unigramEntryCount == 250_000)
        #expect(freq.bigramEntryCount == 900_000)

        #expect(freq.unigramLog10("yarın") > freq.unigramLog10("yarin") + 2.0)
        #expect(freq.unigramLog10("iş") > freq.unigramLog10("is") + 1.5)
        #expect(freq.unigramLog10("ise") > freq.unigramLog10("işe") + 1.0)
        #expect(freq.pmiBoost(previous: "işe", current: "gittim") > freq.pmiBoost(previous: "ise", current: "gittim"))
    }

    @Test("Strict one-way guarantee never strips or toggles existing Turkish diacritics")
    func mixedTextOneWayGuarantee() {
        let samples: [(input: String, expected: String)] = [
            ("Bugün dışarı çıkacagim icin cok mutluyum.", "Bugün dışarı çıkacağım için çok mutluyum."),
            ("Öğretmenimiz ödevlerin yarın teslim edilmesini soyledi.", "Öğretmenimiz ödevlerin yarın teslim edilmesini söyledi."),
            ("Dışarıda yağmur yagiyor ve şemsiye lazım.", "Dışarıda yağmur yağıyor ve şemsiye lazım."),
            ("İstanbul'da Şemsiye ve Irmak sokakları çok kalabalık.", "İstanbul'da Şemsiye ve Irmak sokakları çok kalabalık.")
        ]

        for (input, expected) in samples {
            let result = Self.engine.correct(input, mode: .character)
            #expect(result.correctedText == expected)
        }
    }

    @Test("Bucket 0 protects English terms, foreign suffixes, and Tier 0 spans")
    func bucket0Protection() {
        let sentence = "Yeni driver guncellemesi, feedback ve loglarini \"Search\" ile https://tdk.gov.tr ve ./scripts/bundle-app.sh uzerinden TDK API iOS GPT-4 MaviKutu icinde inceledik."
        let result = Self.engine.correct(sentence, mode: .character)

        #expect(
            result.correctedText ==
            "Yeni driver güncellemesi, feedback ve loglarini \"Search\" ile https://tdk.gov.tr ve ./scripts/bundle-app.sh üzerinden TDK API iOS GPT-4 MaviKutu içinde inceledik."
        )
        for preserved in ["driver", "feedback", "loglarini", "\"Search\"", "https://tdk.gov.tr", "./scripts/bundle-app.sh", "TDK", "API", "iOS", "GPT-4", "MaviKutu"] {
            #expect(result.correctedText.contains(preserved))
        }
    }

    @Test("Turkish words that only look like an English stem plus suffix are restored, mixed words are not")
    func englishLookingTurkishInflections() {
        let restored = [
            ("Oturum suresi doldu.", "Oturum süresi doldu."),
            ("Kartiniz reddedildi.", "Kartınız reddedildi."),
            ("Fontlari yukle", "Fontları yükle"),
            ("Dugmeyi basili tut.", "Düğmeyi basılı tut.")
        ]
        for (input, expected) in restored {
            #expect(Self.engine.correct(input, mode: .character).correctedText == expected)
        }

        for mixed in ["loglarini", "loglari", "taski", "testini", "diskini", "commitlerini"] {
            let result = Self.engine.correct("Yeni \(mixed) kontrol ettik.", mode: .character)
            #expect(result.correctedText == "Yeni \(mixed) kontrol ettik.")
        }
    }

    @Test("A rare valid word yields to a far more common Turkish spelling, capitalized words need more evidence")
    func rareValidOriginals() {
        #expect(Self.engine.correct("Listeniz bos.", mode: .character).correctedText == "Listeniz boş.")
        #expect(
            Self.engine.correct("Dun aksam Kusum hakkinda konustuk.", mode: .character).correctedText
                == "Dün akşam Kusum hakkında konuştuk."
        )
    }

    @Test("Turkish sentences in capitals and clearly Turkish quotes are restored, acronyms and labels are not")
    func capitalsAndQuotes() {
        let samples = [
            ("LUTFEN KAPIYI ACIK BIRAKMAYIN", "LÜTFEN KAPIYI AÇIK BIRAKMAYIN"),
            ("IBAN VE TC KIMLIK NUMARANIZI GIRINIZ", "IBAN VE TC KİMLİK NUMARANIZI GİRİNİZ"),
            ("\"Gorusuruz\" dedi ve gitti.", "\"Görüşürüz\" dedi ve gitti."),
            ("\"Search\" dugmesine bas.", "\"Search\" düğmesine bas.")
        ]
        for (input, expected) in samples {
            #expect(Self.engine.correct(input, mode: .character).correctedText == expected)
        }
        for untouched in ["TDK", "NATO API SQL USB", "PLEASE DO NOT ENTER THIS ROOM", "SIEMENS", "AÇIK KAPI SINIRI"] {
            #expect(Self.engine.correct(untouched, mode: .character).correctedText == untouched)
        }
    }

    @Test("Personal Dictionary terms stay as typed inside capitals and quotes")
    func capitalsRespectPersonalDictionary() {
        let result = Self.engine.correct(
            "GUNES YAZILIM ILE CALISIYORUZ",
            mode: .character,
            additionalPersonalTerms: ["GUNES"]
        )
        #expect(result.correctedText == "GUNES YAZILIM İLE ÇALIŞIYORUZ")

        let quoted = Self.engine.correct(
            "\"Gunes\" dugmesine bas.",
            mode: .character,
            additionalPersonalTerms: ["Gunes"]
        )
        #expect(quoted.correctedText == "\"Gunes\" düğmesine bas.")
    }

    @Test("Suggestions offer only spellings that could have been meant")
    func plausibleSuggestionsOnly() {
        func suggestions(_ text: String) -> [String: [String]] {
            Dictionary(
                Self.engine.correct(text, mode: .character).ambiguousSuggestions.map { ($0.original, $0.candidates) },
                uniquingKeysWith: { first, _ in first }
            )
        }

        let common = suggestions("Bu iki sorun son oturum ile ilgili, ses ve pil dolu.")
        #expect(common.isEmpty, "Unexpected suggestions: \(common)")
        #expect(suggestions("Yeni bir isim bulduk.")["isim"] == ["işim"])
        #expect(suggestions("Dun oldu.")["oldu"] == ["öldü"])
    }

    @Test("Bucket 1 restores unambiguous ASCII words including 8+-mutable-char Turkish words")
    func bucket1Restoration() {
        let result = Self.engine.correct(
            "universiteli yeni sehir kutuphanesinde turkce calismak ve belirginlestirememissek bunu duzeltecek",
            mode: .character
        )
        #expect(
            result.correctedText ==
            "üniversiteli yeni şehir kütüphanesinde türkçe çalışmak ve belirginleştirememişsek bunu düzeltecek"
        )
        let nonBucket1 = result.edits.filter { $0.origin != .character || $0.bucket != .bucket1 }.map {
            "\($0.original)->\($0.replacement)(\($0.bucket?.rawValue ?? "nil"),\($0.alternatives))"
        }
        #expect(nonBucket1.isEmpty)
    }

    @Test("Bucket 2 disambiguates high-skew pairs and collocations while preserving ambiguous originals")
    func bucket2DisambiguationAndPreservation() {
        let highSkew = Self.engine.correct("Bu is yarin aksam bitecek.", mode: .character)
        #expect(highSkew.correctedText == "Bu iş yarın akşam bitecek.")

        let collocation = Self.engine.correct("Sabah erkenden ise gittim.", mode: .character)
        #expect(collocation.correctedText == "Sabah erkenden işe gittim.")

        let englishCollisionInTurkish = Self.engine.correct("dugmesine basin.", mode: .character)
        #expect(englishCollisionInTurkish.correctedText == "düğmesine basın.")

        // Ambiguous or valid Turkish/English originals must remain untouched
        let conditionalIse = Self.engine.correct("Hava güzel ise çıkarız.", mode: .character)
        #expect(conditionalIse.correctedText == "Hava güzel ise çıkarız.")

        let validSok = Self.engine.correct("Fişi prize sok.", mode: .character)
        #expect(validSok.correctedText == "Fişi prize sok.")
        #expect(validSok.ambiguousSuggestions.contains { $0.original == "sok" && $0.candidates.contains("şok") })

        let validSon = Self.engine.correct("Son karar bu.", mode: .character)
        #expect(validSon.correctedText == "Son karar bu.")

        let englishPhrase = Self.engine.correct("The Last of Us", mode: .character)
        #expect(englishPhrase.correctedText == "The Last of Us")
    }

    @Test("Character mode obeys scope boundary without changing capitalization or punctuation spacing")
    func characterModeScopeBoundary() {
        let result = Self.engine.correct("yarin disari cikacagim ?", mode: .character)
        #expect(result.correctedText == "yarın dışarı çıkacağım ?")
    }

    @Test("Edit provenance tracks exact original and corrected UTF-16 ranges even on NFD input")
    func editProvenanceAndNFDMapping() {
        // "I\u{0307}stanbul'da disari cikacagim" -> "I\u{0307}" is 2 UTF-16 code units in original, 1 in NFC
        let nfdInput = "I\u{0307}stanbul'da disari cikacagim"
        let result = Self.engine.correct(nfdInput, mode: .character)

        #expect(result.correctedText == "İstanbul'da dışarı çıkacağım")
        #expect(result.edits.count == 2)

        let nsOriginal = nfdInput as NSString
        let nsCorrected = result.correctedText as NSString

        for edit in result.edits {
            #expect(edit.origin == .character)
            #expect(edit.bucket == .bucket1)
            let origSlice = nsOriginal.substring(with: NSRange(location: edit.originalRange.location, length: edit.originalRange.length))
            let corrSlice = nsCorrected.substring(with: NSRange(location: edit.correctedRange.location, length: edit.correctedRange.length))
            #expect(origSlice == edit.original)
            #expect(corrSlice == edit.replacement)
        }
    }

    @Test("Phase 2 v1.1.0: foreign-phrase guard protects English 'is' while numeric/sentence context rescues Turkish 'gun'")
    func phase2ForeignAndSentenceContext() {
        let englishPhrases = [
            "Server is down.",
            "This feature is ready.",
            "System is working."
        ]
        for phrase in englishPhrases {
            let res = Self.engine.correct(phrase, mode: .character)
            #expect(res.correctedText == phrase)
            #expect(res.edits.isEmpty)
        }

        let embeddedEnglish = Self.engine.correct("Bu feature is ready gibi gorunuyor.", mode: .character)
        #expect(embeddedEnglish.correctedText == "Bu feature is ready gibi görünüyor.")

        let numericContext = Self.engine.correct("Son 3 gun kaldi.", mode: .character)
        #expect(numericContext.correctedText == "Son 3 gün kaldı.")

        let firstThreeDays = Self.engine.correct("Ilk 3 gun cok yorucuydu.", mode: .character)
        #expect(firstThreeDays.correctedText == "İlk 3 gün çok yorucuydu.")

        let codeSwitchedTurkish = Self.engine.correct("Sprint gun sonu bitiyor.", mode: .character)
        #expect(codeSwitchedTurkish.correctedText == "Sprint gün sonu bitiyor.")

        let englishGun = Self.engine.correct("New gun arrived.", mode: .character)
        #expect(englishGun.correctedText == "New gun arrived.")
        #expect(englishGun.edits.isEmpty)
    }

    @Test("Phase 2 v1.1.0: restores Turkish proper-noun apostrophe suffixes while preserving foreign stems")
    func phase2TurkishApostropheSuffixes() {
        let turkishCities = Self.engine.correct(
            "Ankara'yi gezdik ve Marmara'nin kiyisinda yuruduk.",
            mode: .character
        )
        #expect(turkishCities.correctedText == "Ankara'yı gezdik ve Marmara'nın kıyısında yürüdük.")

        let stemAndSuffix = Self.engine.correct(
            "Aralik'in 18'inde Ataturk'u andik, Eylul'un sonunda bulustuk.",
            mode: .character
        )
        #expect(stemAndSuffix.correctedText == "Aralık'ın 18'inde Atatürk'ü andık, Eylül'ün sonunda buluştuk.")

        // Combined mode capitalization + stem + suffix merge produces exact UTF-16 ranges
        let combined = Self.engine.correct("aralik'in sonunda bulusalim.", mode: .combined)
        #expect(combined.correctedText == "Aralık'ın sonunda buluşalım.")
        let origNS = combined.originalText as NSString
        let corrNS = combined.correctedText as NSString
        for edit in combined.edits {
            #expect(origNS.substring(with: NSRange(location: edit.originalRange.location, length: edit.originalRange.length)) == edit.original)
            #expect(corrNS.substring(with: NSRange(location: edit.correctedRange.location, length: edit.correctedRange.length)) == edit.replacement)
        }

        // Foreign stems and Tier 0/1 entities must keep their apostrophe suffixes 100% untouched
        let foreignProtected = "Apple'da Docker'dan GitHub'ta iPhone'u Intel'in Netflix'in MaviKutu'nun API'ye"
        let foreignRes = Self.engine.correct(
            foreignProtected,
            mode: .combined,
            additionalPersonalTerms: ["MaviKutu"]
        )
        #expect(foreignRes.correctedText == foreignProtected)
        #expect(foreignRes.edits.isEmpty)
    }

    @Test("Phase 3 v1.1.0: bidirectional Bucket 2 Viterbi chains and 8+-mutable-char agglutinative words")
    func phase3ViterbiChainsAndLongAgglutinativeWords() {
        let chains: [(String, String)] = [
            ("uc gun sonra gorusuruz", "üç gün sonra görüşürüz"),
            ("on uc yasinda", "on üç yaşında"),
            ("ic isleri bakanligi", "iç işleri bakanlığı"),
            ("yuz yil sonra", "yüz yıl sonra")
        ]
        for (input, expected) in chains {
            let res = Self.engine.correct(input, mode: .character)
            #expect(res.correctedText == expected, "Input '\(input)' produced '\(res.correctedText)' instead of '\(expected)'")
        }

        // Negative guard: English phrases must never hallucinate Turkish context through Viterbi chains
        for english in ["Turn on gun.", "Server is down."] {
            let res = Self.engine.correct(english, mode: .character)
            #expect(res.correctedText == english)
            #expect(res.edits.isEmpty)
        }

        // Long agglutinative Turkish words with 8+ mutable ASCII positions
        let longWords: [(String, String)] = [
            ("karsilastirildiginda", "karşılaştırıldığında"),
            ("gorusemeyecegimizi", "görüşemeyeceğimizi"),
            ("duzenleyebileceginiz", "düzenleyebileceğiniz"),
            ("calistirabildigimiz", "çalıştırabildiğimiz")
        ]
        for (input, expected) in longWords {
            let res = Self.engine.correct(input, mode: .character)
            #expect(res.correctedText == expected, "Long word '\(input)' produced '\(res.correctedText)' instead of '\(expected)'")
        }
    }

    @Test("v1.2.1: names attested as typed stay untouched and offer a plausible Turkish form as a suggestion")
    func attestedForeignNamesBecomeSuggestions() {
        // `İcardı` and `Mancını` occur nowhere, so they are not offered.
        for (name, candidate) in [("Icardi", nil), ("Sato", "Şato"), ("Mancini", nil)] as [(String, String?)] {
            let input = "\(name) hakkinda konustuk."
            let res = Self.engine.correct(input, mode: .character)
            #expect(res.correctedText == "\(name) hakkında konuştuk.")
            let offered = res.ambiguousSuggestions.filter { $0.original == name }.flatMap(\.candidates)
            #expect(offered == (candidate.map { [$0] } ?? []))
        }

        // Common Turkish names typed without diacritics are still restored.
        let turkish = Self.engine.correct("Cagri, Cigdem ve Sahin geldi.", mode: .character)
        #expect(turkish.correctedText == "Çağrı, Çiğdem ve Şahin geldi.")
    }
}
