import Foundation

/// Finds words that Tier 0 protects by their shape but that are clearly Turkish text: sentences typed in
/// capitals (`LUTFEN KAPIYI ACIK BIRAKMAYIN`) and short quotes (`"Gorusuruz"`).
///
/// The tokens stay protected for every other stage; only character restoration may change them.
struct ProtectedTurkishText {
    /// International acronyms that are also Turkish words, or would be with a dotted `İ`.
    private static let acronyms: Set<String> = [
        "AI", "BIOS", "CD", "CIA", "CIO", "DI", "DIN", "DVI", "FBI", "FIBA", "FIFA", "GIF", "GPIO", "GUI",
        "HDMI", "IAN", "IATA", "IBAN", "IBM", "ICAO", "ICC", "ICQ", "ID", "IDE", "IEC", "IELTS", "IMAP", "IMDB",
        "IMEI", "IMF", "IMO", "INC", "IOS", "IOT", "IP", "IPO", "IPTV", "IQ", "ISBN", "ISO", "ISP", "IT", "ITU",
        "JSON", "KPI", "LINUX", "MAC", "MIDI", "MIT", "MMI", "MRI", "NASDAQ", "NATO", "NFC", "OCR", "OEM", "OLED", "OS",
        "PCI", "PIN", "RFID", "ROI", "SCSI", "SEO", "SIM", "SMS", "SOS", "SSID", "SSO", "SUV", "UEFA", "UI",
        "UNESCO", "UNICEF", "UPS", "URI", "URL", "USB", "UTC", "UX", "VIP", "VISA", "WIFI", "XI"
    ]
    /// Short words too common in Turkish to be acronyms (ASCII form).
    private static let functionWords: Set<String> = [
        "BIR", "BU", "COK", "DA", "DE", "DEGIL", "ICIN", "ILE", "KI", "MI", "SU", "VE", "VEYA", "YA"
    ]
    private static let minimumEvidenceLength = 4
    /// A sentence of one capitalized word has no context, so the word must be long and common (`TESEKKURLER!`).
    private static let minimumLoneWordLength = 6
    private static let minimumLoneWordUnigramLog10 = -6.0

    let dictionary: HunspellDictionary
    let englishWordlist: EnglishWordlist
    let frequencyTable: TurkishFrequencyTable

    private enum Language {
        case turkish, foreign, unclear
    }

    /// Whether the decision model may weigh a protected token: capitals inside ordinary text (`YOK`, `FETO`) and
    /// words that may be a foreign name or a Turkish word (`Islam'a`, `Dali`).
    func isWorthWeighing(_ token: Token) -> Bool {
        guard let protection = token.protection else { return false }
        switch protection.tier {
        case .tier0Structural:
            return protection.structuralKind == .allCapsAcronym && !Self.acronyms.contains(token.stemText)
        case .tier2BCollidingEntity:
            return true
        case .tier1PersonalDictionary, .tier2ANonCollidingEntity, .tier3MultiWordEntity:
            return false
        }
    }

    /// Indices of protected tokens that character restoration may change.
    func restorableIndices(in tokens: [Token]) -> Set<Int> {
        var restorable: Set<Int> = []
        var capitals: [Int] = []
        var label: [Int] = []
        var sentenceHasOtherWords = false

        func closeCapitals() {
            // Turkish must outweigh foreign words, so `PLEASE DO NOT ENTER` and `NATO API SQL` stay as typed.
            let words = capitals.filter { !Self.isNumeric(tokens[$0]) }
            if words.count >= 2 {
                let languages = words.map { language(of: tokens[$0].stemText) }
                let turkishCount = languages.count { $0 == .turkish }
                if turkishCount > languages.count(where: { $0 == .foreign }) {
                    restorable.formUnion(capitals.filter { !Self.acronyms.contains(tokens[$0].stemText) })
                }
            } else if let only = words.first, !sentenceHasOtherWords, isCommonLoneWord(tokens[only].stemText) {
                restorable.insert(only)
            }
            capitals = []
        }

        func closeLabel() {
            let languages = label.map { language(of: tokens[$0].stemText) }
            if languages.contains(.turkish), !languages.contains(.foreign) {
                restorable.formUnion(label)
            }
            label = []
        }

        for index in tokens.indices {
            let token = tokens[index]
            switch token.kind {
            case .word, .apostropheWord:
                // Personal Dictionary terms keep the structural kind but have a higher tier; they are never changed.
                let shape = token.protection?.tier == .tier0Structural ? token.protection?.structuralKind : nil
                if shape == .quotedUILabel {
                    label.append(index)
                }
                if shape == .allCapsAcronym || Self.isNumericWithCapitalSuffix(token) {
                    capitals.append(index)
                } else if token.text.contains(where: \.isLowercase) {
                    sentenceHasOtherWords = true
                    closeCapitals()
                }
            case .whitespace:
                if token.text.contains(where: \.isNewline) {
                    closeCapitals()
                    closeLabel()
                    sentenceHasOtherWords = false
                }
            case .punctuation:
                closeLabel()
                if token.text.contains(where: { ".!?;:…".contains($0) }) {
                    closeCapitals()
                    sentenceHasOtherWords = false
                }
            case .protectedSpan:
                sentenceHasOtherWords = true
            }
        }
        closeCapitals()
        closeLabel()
        return restorable
    }

    private func isCommonLoneWord(_ word: String) -> Bool {
        word.count >= Self.minimumLoneWordLength && language(of: word) == .turkish
            && (readings(of: word).map(frequencyTable.unigramLog10).max() ?? -.infinity) >= Self.minimumLoneWordUnigramLog10
    }

    private func readings(of word: String) -> [String] {
        let isValid = CandidateGenerator.isValidTurkishWord(word, dictionary: dictionary)
        return (isValid ? [word] : [])
            + CandidateGenerator.generate(for: word, gpaPredictions: [], dictionary: dictionary).validAlternatives
    }

    private func language(of word: String) -> Language {
        if Self.functionWords.contains(TurkishLocale.asciiFolded(word)) { return .turkish }
        guard word.count >= Self.minimumEvidenceLength else { return .unclear }

        let readings = readings(of: word)
        let best = readings.map(frequencyTable.unigramLog10).max() ?? -.infinity
        if englishWordlist.contains(word) { return best >= -4.5 ? .unclear : .foreign }

        // Long inflected forms may be missing from the frequency table (`Sıkıştır`).
        let isAttested = best > TurkishFrequencyTable.unseenUnigramLog10
        return isAttested || (!readings.isEmpty && word.count > Self.minimumLoneWordLength) ? .turkish : .unclear
    }

    private static func isNumeric(_ token: Token) -> Bool {
        token.protection?.tier == .tier0Structural && token.protection?.structuralKind == .numericOrVersion
    }

    private static func isNumericWithCapitalSuffix(_ token: Token) -> Bool {
        guard isNumeric(token), case let .apostropheWord(_, _, suffix) = token.kind else { return false }
        return suffix.allSatisfy(\.isUppercase)
    }
}
