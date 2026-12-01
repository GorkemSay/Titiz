import Foundation

/// Strictly one-way Turkish diacritic restoration for apostrophe-inflected suffixes attached to
/// confirmed Turkish proper nouns and common stems (e.g. `Ankara'yi -> Ankara'yı`,
/// `Aralik'in -> Aralık'ın`, `Ataturk'u -> Atatürk'ü`, `Eylul'un -> Eylül'ün`).
///
/// Foreign/English stems (`Apple'da`, `Docker'dan`, `GitHub'ta`, `iPhone'u`, `Intel'den`, `Netflix'in`),
/// Tier 0 structural spans, Tier 1 Personal Dictionary entries, and Tier 3 multi-word entities are never touched.
public enum TurkishApostropheSuffixRestorer {
    private enum VowelHarmonyClass {
        case frontUnrounded // e, i
        case backUnrounded  // a, ı
        case backRounded    // o, u
        case frontRounded   // ö, ü
    }

    /// Canonical Turkish proper nouns without diacritics that may be absent from `tr_TR.dic`
    /// or collide with English news corpora (`en_common_tech.txt`), e.g. `Ankara`, `Bursa`, `Marmara`.
    private static let knownTurkishProperStemsLower: Set<String> = [
        "ankara", "bursa", "antalya", "adana", "konya", "trabzon", "samsun", "kayseri",
        "mersin", "edirne", "sivas", "malatya", "erzurum", "van", "ordu", "rize",
        "sinop", "hatay", "kars", "bolu", "yalova", "kocaeli", "sakarya", "manisa",
        "denizli", "amasya", "kastamonu", "zonguldak", "bilecik", "afyon", "isparta",
        "burdur", "karaman", "aksaray", "yozgat", "bayburt", "giresun", "artvin",
        "ardahan", "bitlis", "tunceli", "kilis", "osmaniye", "gaziantep", "mardin",
        "batman", "siirt", "hakkari", "marmara", "anadolu", "trakya", "ege",
        "akdeniz", "karadeniz", "ocak", "nisan", "haziran", "temmuz", "ekim",
        "pazartesi", "cuma", "cumartesi", "pazar"
    ]

    private static let palatalLoanwordStems: [String: VowelHarmonyClass] = [
        "saat": .frontUnrounded,
        "hayal": .frontUnrounded,
        "kalp": .frontUnrounded,
        "hal": .frontUnrounded,
        "harf": .frontUnrounded,
        "alkol": .frontRounded,
        "kontrol": .frontRounded,
        "sembol": .frontRounded,
        "rol": .frontRounded,
        "gol": .frontRounded
    ]

    /// Strictly one-way ASCII -> Turkish suffix mappings for back-unrounded stems (`a, ı`).
    private static let backUnroundedSuffixMap: [String: String] = [
        "i": "ı", "yi": "yı", "si": "sı",
        "in": "ın", "nin": "nın",
        "im": "ım", "imiz": "ımız", "iniz": "ınız",
        "li": "lı", "lik": "lık", "siz": "sız",
        "dir": "dır", "tir": "tır", "mis": "mış",
        "ini": "ını", "ina": "ına", "inda": "ında", "indan": "ından",
        "sini": "sını", "sina": "sına", "sinda": "sında", "sindan": "sından",
        "lari": "ları", "larin": "ların", "larini": "larını", "larina": "larına"
    ]

    /// Strictly one-way ASCII -> Turkish suffix mappings for front-rounded stems (`ö, ü`).
    private static let frontRoundedSuffixMap: [String: String] = [
        "u": "ü", "yu": "yü", "su": "sü",
        "un": "ün", "nun": "nün",
        "um": "üm", "umuz": "ümüz", "unuz": "ünüz",
        "lu": "lü", "luk": "lük", "suz": "süz",
        "dur": "dür", "tur": "tür", "mus": "müş",
        "unu": "ünü", "sunu": "sünü"
    ]

    /// Strictly one-way ASCII -> Turkish suffix mappings for front-unrounded stems (`e, i`).
    private static let frontUnroundedSuffixMap: [String: String] = [
        "mis": "miş"
    ]

    /// Strictly one-way ASCII -> Turkish suffix mappings for back-rounded stems (`o, u`).
    private static let backRoundedSuffixMap: [String: String] = [
        "mus": "muş"
    ]

    /// Returns a restored Turkish suffix if `token` is an apostrophe-inflected confirmed Turkish stem
    /// whose ASCII suffix unambiguously requires one-way diacritic restoration, or `nil` otherwise.
    public static func restoreSuffixIfApplicable(
        for token: Token,
        finalStem: String,
        englishWordlist: EnglishWordlist,
        dictionary: HunspellDictionary
    ) -> String? {
        guard case let .apostropheWord(_, _, suffix) = token.kind else {
            return nil
        }

        // Only evaluate lowercase ASCII suffixes so existing Turkish diacritics and ALL-CAPS suffixes are untouched.
        guard !suffix.isEmpty, suffix.allSatisfy({ $0.isASCII && $0.isLowercase }) else {
            return nil
        }

        // Never mutate suffixes on Tier 0 structural spans, Tier 1 Personal Dictionary, or Tier 3 multi-word entities.
        if let protection = token.protection {
            switch protection.tier {
            case .tier0Structural, .tier1PersonalDictionary, .tier3MultiWordEntity:
                return nil
            case .tier2BCollidingEntity:
                if protection.reason == "Foreign stem with Turkish apostrophe suffix" {
                    return nil
                }
            case .tier2ANonCollidingEntity:
                break
            }
        }

        guard isConfirmedTurkishStem(finalStem, englishWordlist: englishWordlist, dictionary: dictionary) else {
            return nil
        }

        guard let harmony = harmonyClass(for: finalStem) else {
            return nil
        }

        let candidate: String?
        switch harmony {
        case .backUnrounded:
            candidate = backUnroundedSuffixMap[suffix]
        case .frontRounded:
            candidate = frontRoundedSuffixMap[suffix]
        case .frontUnrounded:
            candidate = frontUnroundedSuffixMap[suffix]
        case .backRounded:
            candidate = backRoundedSuffixMap[suffix]
        }

        guard let restored = candidate, restored != suffix else {
            return nil
        }
        return restored
    }

    // MARK: - Private Helpers

    private static func isConfirmedTurkishStem(
        _ stem: String,
        englishWordlist: EnglishWordlist,
        dictionary: HunspellDictionary
    ) -> Bool {
        let lower = TurkishLocale.lowercased(stem)
        if knownTurkishProperStemsLower.contains(lower) {
            return true
        }
        if TurkishLocale.containsTurkishDiacritic(stem) {
            return true
        }
        if !englishWordlist.contains(stem),
           CandidateGenerator.isValidTurkishWord(stem, dictionary: dictionary) {
            return true
        }
        return false
    }

    private static func harmonyClass(for stem: String) -> VowelHarmonyClass? {
        let lower = TurkishLocale.lowercased(stem)
        if let override = palatalLoanwordStems[lower] {
            return override
        }

        for ch in lower.reversed() {
            switch ch {
            case "e", "i":
                return .frontUnrounded
            case "a", "ı":
                return .backUnrounded
            case "o", "u":
                return .backRounded
            case "ö", "ü":
                return .frontRounded
            default:
                continue
            }
        }
        return nil
    }
}
