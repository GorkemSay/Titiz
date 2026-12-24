import Foundation

/// Strictly one-way Turkish diacritic restoration for apostrophe-inflected suffixes attached to
/// confirmed Turkish proper nouns and common stems (e.g. `Ankara'yi -> Ankara'yı`,
/// `Aralik'in -> Aralık'ın`, `Ataturk'u -> Atatürk'ü`, `Eylul'un -> Eylül'ün`).
///
/// Foreign/English stems (`Apple'da`, `Docker'dan`, `GitHub'ta`, `iPhone'u`, `Intel'den`, `Netflix'in`),
/// Tier 0 structural spans other than numbers (`3'uncu -> 3'üncü`, `2024'un -> 2024'ün`), Tier 1 Personal Dictionary entries, and Tier 3 multi-word entities are never touched.
public enum TurkishApostropheSuffixRestorer {
    private enum VowelHarmonyClass {
        case frontUnrounded // e, i
        case backUnrounded  // a, ı
        case backRounded    // o, u
        case frontRounded   // ö, ü

        init?(vowel: Character) {
            switch vowel {
            case "e", "i": self = .frontUnrounded
            case "a", "ı": self = .backUnrounded
            case "o", "u": self = .backRounded
            case "ö", "ü": self = .frontRounded
            default: return nil
            }
        }

        var isFront: Bool { self == .frontUnrounded || self == .frontRounded }

        var highVowel: Character {
            switch self {
            case .frontUnrounded: return "i"
            case .backUnrounded: return "ı"
            case .backRounded: return "u"
            case .frontRounded: return "ü"
            }
        }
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
        "gol": .frontRounded,
        "ihtimal": .frontUnrounded, "istiklal": .frontUnrounded, "hilal": .frontUnrounded,
        "kemal": .frontUnrounded, "cemal": .frontUnrounded, "celal": .frontUnrounded,
        "bilal": .frontUnrounded, "nihal": .frontUnrounded, "zuhal": .frontUnrounded,
        "iclal": .frontUnrounded, "meral": .frontUnrounded, "nepal": .frontUnrounded,
        "senegal": .frontUnrounded, "resul": .frontRounded, "kabul": .frontRounded
    ]

    /// Returns a restored Turkish suffix if `token` is an apostrophe-inflected confirmed Turkish stem
    /// whose ASCII suffix unambiguously requires one-way diacritic restoration, or `nil` otherwise.
    public static func restoreSuffixIfApplicable(
        for token: Token,
        finalStem: String,
        isTurkishCapitals: Bool = false,
        englishWordlist: EnglishWordlist,
        dictionary: HunspellDictionary
    ) -> String? {
        guard case let .apostropheWord(_, _, suffix) = token.kind else {
            return nil
        }

        if isTurkishCapitals, suffix.allSatisfy(\.isUppercase) {
            let numeral = TurkishNumeralReading.lastWord(of: finalStem)
            guard numeral != nil
                || isConfirmedTurkishStem(finalStem, englishWordlist: englishWordlist, dictionary: dictionary)
            else { return nil }
            return restoredCapitals(suffix, after: numeral ?? finalStem)
        }

        // Only evaluate lowercase ASCII suffixes so existing Turkish diacritics and other ALL-CAPS suffixes are untouched.
        guard !suffix.isEmpty, suffix.allSatisfy({ $0.isASCII && $0.isLowercase }) else {
            return nil
        }

        // Never mutate suffixes on Tier 0 structural spans, Tier 1 Personal Dictionary, or Tier 3 multi-word entities.
        if let protection = token.protection {
            switch protection.tier {
            case .tier0Structural:
                guard let numeral = TurkishNumeralReading.lastWord(of: finalStem) else { return nil }
                return restored(suffix, after: numeral)
            case .tier1PersonalDictionary, .tier3MultiWordEntity:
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

        return restored(suffix, after: finalStem)
    }

    // MARK: - Private Helpers

    /// `NIN` -> `NİN` after `TÜRKİYE`, unless that would remove a Turkish character that was typed.
    private static func restoredCapitals(_ suffix: String, after word: String) -> String? {
        let typed = TurkishLocale.asciiFolded(suffix).lowercased()
        guard let result = spelling(of: typed, after: word).map(TurkishLocale.uppercased), result != suffix,
              zip(suffix, result).allSatisfy({ $0 == $1 || CandidateGenerator.turkishCounterpart(for: $0) == $1 })
        else { return nil }
        return result
    }

    private static func restored(_ suffix: String, after word: String) -> String? {
        guard let result = spelling(of: suffix, after: word), result != suffix else { return nil }
        return result
    }

    /// Whether `suffix` is a sequence of noun suffixes spelled the way they follow `word` (`sı` after `naira`).
    static func isRegularSuffix(_ suffix: String, after word: String) -> Bool {
        spelling(of: TurkishLocale.asciiFolded(suffix), after: word) == suffix
    }

    /// The Turkish spelling of an ASCII `suffix`, or `nil` if it does not fit the word before it.
    private static func spelling(of suffix: String, after word: String) -> String? {
        guard let harmony = harmonyClass(for: word), let last = TurkishLocale.lowercased(word).last else {
            return nil
        }
        let isVoiceless = "fstkçşhp".contains(last)
        return parse(suffix[...], slot: 0, harmony: harmony, isAfterVoiceless: isVoiceless)
    }

    /// Turkish suffixes in the order they attach; every slot is optional.
    ///
    /// `I` is `ı/i/u/ü` and `A` is `a/e`, both chosen by vowel harmony. `C` is `c/ç`, chosen by the preceding
    /// sound. Other letters stand for themselves, including the fixed vowels of `ki` and `ken`.
    private static let suffixSlots: [[String]] = [
        ["IncI", "ncI", "lI", "lIk", "lIğ", "sIz", "CI", "CA"],
        ["lAr"],
        ["I", "sI", "Im", "In", "m", "n", "ImIz", "InIz", "mIz", "nIz"],
        ["I", "yI", "nI", "A", "yA", "nA", "dA", "tA", "ndA", "dAn", "tAn", "ndAn", "In", "nIn", "lA", "ylA"],
        ["ki"],
        ["lAr"],
        ["I", "nI", "yI", "A", "nA", "yA", "dA", "ndA", "dAn", "ndAn", "In", "nIn", "lA", "ylA"],
        [
            "dIr", "tIr", "dIrlAr", "tIrlAr", "ken", "yken",
            "dI", "tI", "ydI", "dIm", "tIm", "ydIm", "dIn", "tIn", "ydIn", "dIk", "tIk", "ydIk",
            "dInIz", "tInIz", "ydInIz", "dIlAr", "tIlAr", "ydIlAr",
            "mIş", "ymIş", "mIşIm", "ymIşIm", "mIşsIn", "ymIşsIn", "mIşIz", "ymIşIz", "mIşlAr", "ymIşlAr",
            "mIştIr", "ymIştIr",
            "sA", "ysA", "sAm", "ysAm", "sAn", "ysAn", "sAk", "ysAk", "sAnIz", "ysAnIz", "sAlAr", "ysAlAr",
            "Im", "yIm", "sIn", "Iz", "yIz", "sInIz"
        ]
    ]

    /// Spells `rest` with Turkish characters, or returns `nil` unless all of it is a sequence of suffixes whose
    /// vowels agree with `harmony`. A suffix that follows another pronunciation is therefore never changed.
    private static func parse(
        _ rest: Substring,
        slot: Int,
        harmony: VowelHarmonyClass,
        isAfterVoiceless: Bool
    ) -> String? {
        if rest.isEmpty { return "" }

        for next in slot..<suffixSlots.count {
            for template in suffixSlots[next] where template.count <= rest.count {
                var current = harmony
                var spelled = ""
                for symbol in template {
                    let letter: Character
                    switch symbol {
                    case "I":
                        letter = current.highVowel
                    case "A":
                        letter = current.isFront ? "e" : "a"
                    case "C":
                        letter = isAfterVoiceless ? "ç" : "c"
                    default:
                        letter = symbol
                    }
                    current = VowelHarmonyClass(vowel: letter) ?? current
                    spelled.append(letter)
                }
                guard rest.hasPrefix(TurkishLocale.asciiFolded(spelled)), let last = spelled.last else { continue }
                if let tail = parse(
                    rest.dropFirst(spelled.count),
                    slot: next + 1,
                    harmony: current,
                    isAfterVoiceless: "fstkçşhp".contains(last)
                ) {
                    return spelled + tail
                }
            }
        }
        return nil
    }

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

        return lower.reversed().lazy.compactMap(VowelHarmonyClass.init(vowel:)).first
    }
}
