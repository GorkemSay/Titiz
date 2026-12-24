// Trains Sources/TitizCore/Resources/context_model.bin: which spelling of a word fits the words around it.
//
//   scripts/fetch-context-corpus.sh <downloads>
//   python3 -I scripts/prepare-context-corpus.py <downloads> <texts>
//   clang++ -O3 -std=c++17 scripts/train-context-model.cpp -o <program>
//   <program> Sources/TitizCore/Resources/{tr_freq,context_model}.bin <texts>/*.txt
//
// Takes about a minute. Retrain the decision model afterwards (scripts/train-decision-model.py).
// Threads update the weights without locks, so two runs differ slightly.
//
// A softmax regression over the spellings that share the same ASCII form (`açar`, `acar`). The features are the
// neighboring words without Turkish characters, so that text typed on an English keyboard looks the same as the
// training text. They must match ContextModel.swift. The file holds hashed weights only: no words and no text.

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iterator>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

using std::string;
using std::vector;

static int bits = 24;
static double keep = 2e-4;
static uint64_t mask;
static vector<float> weights, squares;
static std::unordered_map<uint64_t, uint8_t> frequencies;

static uint64_t fnv(const char* s, size_t n, uint64_t h = 14695981039346656037ull) {
    for (size_t i = 0; i < n; i++) h = (h ^ (uint8_t)s[i]) * 1099511628211ull;
    return h;
}
static uint64_t fnv(const string& s) { return fnv(s.data(), s.size()); }
static uint64_t mix(uint64_t a, uint64_t b) {
    uint64_t h = (a ^ (b * 0x9E3779B97F4A7C15ull)) * 0xBF58476D1CE4E5B9ull;
    h ^= h >> 29;
    h *= 0x94D049BB133111EBull;
    return h ^ (h >> 32);
}

struct Word {
    string lower, folded;
    string suffix{}, foldedSuffix{};  // after an apostrophe
    uint64_t hash = 0, ending = 0;  // of `folded` (2 for words missing from tr_freq.bin) and its last three letters
};
struct Spelling { uint64_t word, ending; };
struct Group { vector<string> texts; vector<Spelling> spellings; double keep = 1; };

static string lastLetters(const string& s, int count) {
    size_t i = s.size();
    while (i > 0 && count > 0) {
        i--;
        if (((uint8_t)s[i] & 0xC0) != 0x80) count--;
    }
    return s.substr(i);
}

// Features of one position; `window` holds the hashes of the words around it, 1 for a sentence boundary.
static const int bag = 7, shared = 5;
static int features(const vector<Word>& s, int at, uint64_t* out) {
    auto word = [&](int i) { return i < 0 || i >= (int)s.size() ? 1ull : s[i].hash; };
    auto ending = [&](int i) { return i < 0 || i >= (int)s.size() ? 1ull : s[i].ending; };
    uint64_t p1 = word(at - 1), p2 = word(at - 2), p3 = word(at - 3);
    uint64_t n1 = word(at + 1), n2 = word(at + 2), n3 = word(at + 3);
    uint64_t pe = ending(at - 1), ne = ending(at + 1);
    int n = 0;
    // Weighed by the ending of the spelling, so that rare words profit too.
    out[n++] = mix(p1, 101);
    out[n++] = mix(n1, 102);
    out[n++] = mix(pe, 103);
    out[n++] = mix(ne, 104);
    out[n++] = mix(mix(pe, ne), 105);
    // Weighed by the spelling itself.
    out[n++] = mix(0, 1);
    out[n++] = mix(p1, 2);
    out[n++] = mix(n1, 3);
    out[n++] = mix(p2, 4);
    out[n++] = mix(n2, 5);
    out[n++] = mix(p3, 6);
    out[n++] = mix(n3, 7);
    out[n++] = mix(mix(p2, p1), 8);
    out[n++] = mix(mix(p1, n1), 9);
    out[n++] = mix(mix(n1, n2), 10);
    out[n++] = mix(pe, 11);
    out[n++] = mix(ne, 12);
    for (int d = 1; d <= bag; d++) {
        if (at - d >= 0) out[n++] = mix(word(at - d), 13);
        if (at + d < (int)s.size()) out[n++] = mix(word(at + d), 13);
    }
    return n;
}

// Features of a suffix after an apostrophe (`Apple'ın`): the word before it and its last letters.
static int suffixFeatures(const Word& s, uint64_t* out) {
    int n = 0;
    out[n++] = mix(0, 201);
    out[n++] = mix(frequencies.count(fnv(s.lower)) ? fnv(s.lower) : 2, 202);
    for (int length = 1; length <= 4; length++) out[n++] = mix(fnv(lastLetters(s.lower, length)), 202 + length);
    return n;
}

static const Group& groupOf(const string& folded, std::unordered_map<string, Group>& cache) {
    auto found = cache.find(folded);
    if (found != cache.end()) return found->second;
    static const std::unordered_map<char, string> special = {
        {'c', "ç"}, {'g', "ğ"}, {'i', "ı"}, {'o', "ö"}, {'s', "ş"}, {'u', "ü"}};
    vector<int> positions;
    for (int i = 0; i < (int)folded.size(); i++) if (special.count(folded[i])) positions.push_back(i);
    Group group;
    if (!positions.empty() && positions.size() <= 10) {
        double total = 0;
        for (int m = 0; m < 1 << positions.size(); m++) {
            string text;
            int p = 0;
            for (int i = 0; i < (int)folded.size(); i++) {
                bool can = p < (int)positions.size() && positions[p] == i;
                if (can && (m >> p & 1)) text += special.at(folded[i]); else text += folded[i];
                if (can) p++;
            }
            auto f = frequencies.find(fnv(text));
            if (f == frequencies.end()) continue;
            total += std::pow(10, -8.0 + f->second / 255.0 * 7.0);
            group.spellings.push_back({fnv(text), fnv(lastLetters(text, 3))});
            group.texts.push_back(text);
        }
        if (group.texts.size() < 2) group = Group();
        // Very common words are seen often enough in a part of the text.
        group.keep = std::min(1.0, std::sqrt(keep / std::max(total, 1e-9)));
    }
    return cache.emplace(folded, group).first->second;
}

struct Tally { long unclear = 0, examples = 0, right = 0, prior = 0; double loss = 0; };

static void learnFrom(const Group& group, const string& lower, const uint64_t* f, int n, int sharedCount,
                      bool isSuffix, bool train, float rate, Tally& tally);

static void learn(const vector<Word>& s, bool train, float rate, std::unordered_map<string, Group>& cache,
                  std::unordered_map<string, Group>& suffixCache, uint64_t& random, Tally& tally, Tally& suffixes) {
    uint64_t f[64];
    for (int at = 0; at < (int)s.size(); at++) {
        if (!s[at].suffix.empty()) {
            const Group& group = groupOf(s[at].foldedSuffix, suffixCache);
            learnFrom(group, s[at].suffix, f, suffixFeatures(s[at], f), 0, true, train, rate, suffixes);
        }
        const Group& group = groupOf(s[at].folded, cache);
        if (group.spellings.empty()) continue;
        random = random * 6364136223846793005ull + 1442695040888963407ull;
        if (train && (random >> 11) * 0x1p-53 > group.keep) continue;
        learnFrom(group, s[at].lower, f, features(s, at, f), shared, false, train, rate, tally);
    }
}

static void learnFrom(const Group& group, const string& lower, const uint64_t* f, int n, int sharedCount,
                      bool isSuffix, bool train, float rate, Tally& tally) {
    int count = (int)group.spellings.size();
    if (count < 2 || count > 32) return;
    int gold = -1;
    for (int k = 0; k < count; k++) if (group.texts[k] == lower) gold = k;
    if (gold < 0) return;
    uint64_t index[32][64];
    double z[32], top = -1e9;
    for (int k = 0; k < count; k++) {
        z[k] = 0;
        for (int i = 0; i < n; i++) {
            index[k][i] = mix(f[i], i < sharedCount ? group.spellings[k].ending : group.spellings[k].word) & mask;
            z[k] += weights[index[k][i]];
        }
        top = std::max(top, z[k]);
    }
    double sum = 0;
    for (int k = 0; k < count; k++) sum += std::exp(z[k] - top);
    // The app leaves a suffix alone unless the odds are clear.
    if (isSuffix && !train) {
        vector<double> sorted(z, z + count);
        std::sort(sorted.rbegin(), sorted.rend());
        if (sorted[0] - sorted[1] < 2) { tally.unclear++; return; }
    }
    tally.examples++;
    tally.right += z[gold] == top;
    tally.loss -= z[gold] - top - std::log(sum);
    if (!train) {
        uint8_t most = 0;
        for (auto& x : group.spellings) most = std::max(most, frequencies[x.word]);
        tally.prior += frequencies[group.spellings[gold].word] == most;
        return;
    }
    for (int k = 0; k < count; k++) {
        float g = float(std::exp(z[k] - top) / sum - (k == gold));
        if (std::fabs(g) < 1e-3f) continue;
        for (int i = 0; i < n; i++) {
            uint64_t j = index[k][i];
            float gradient = g + 2e-6f * weights[j];
            squares[j] += gradient * gradient;
            weights[j] -= rate * gradient / std::sqrt(squares[j] + 1.0f);
        }
    }
}

// Calls `use` with every sentence of the text between two offsets.
template <class F> static void sentences(const string& text, size_t from, size_t to, F use) {
    vector<Word> sentence;
    string lower, folded;
    bool afterApostrophe = false;
    auto endWord = [&] {
        if (!lower.empty() && !afterApostrophe)
            sentence.push_back({lower, folded, {}, {}, frequencies.count(fnv(lower)) ? fnv(folded) : 2, fnv(lastLetters(folded, 3))});
        if (!lower.empty() && afterApostrophe && !sentence.empty()) {
            sentence.back().suffix = lower;
            sentence.back().foldedSuffix = folded;
        }
        lower.clear();
        folded.clear();
    };
    auto endSentence = [&] {
        endWord();
        if (sentence.size() > 1) use(sentence);
        sentence.clear();
    };
    for (size_t i = from; i < to; i++) {
        uint8_t c = text[i];
        if (c >= 'a' && c <= 'z') { lower += c; folded += c; continue; }
        if (c == 'I') { lower += "ı"; folded += 'i'; continue; }
        if (c >= 'A' && c <= 'Z') { lower += c + 32; folded += c + 32; continue; }
        if (c >= 0xC3 && c <= 0xC5 && i + 1 < to) {
            uint8_t d = text[++i];
            int code = c << 8 | d;
            switch (code) {
                case 0xC387: case 0xC3A7: lower += "ç"; folded += 'c'; break;
                case 0xC49E: case 0xC49F: lower += "ğ"; folded += 'g'; break;
                case 0xC4B0: lower += 'i'; folded += 'i'; break;
                case 0xC4B1: lower += "ı"; folded += 'i'; break;
                case 0xC396: case 0xC3B6: lower += "ö"; folded += 'o'; break;
                case 0xC59E: case 0xC59F: lower += "ş"; folded += 's'; break;
                case 0xC39C: case 0xC3BC: lower += "ü"; folded += 'u'; break;
                default: lower += (char)c; lower += (char)d; folded += (char)c; folded += (char)d;
            }
            continue;
        }
        if (c >= '0' && c <= '9') {
            endWord();
            afterApostrophe = false;
            while (i + 1 < to && ((text[i + 1] >= '0' && text[i + 1] <= '9')
                || ((text[i + 1] == '.' || text[i + 1] == ',') && i + 2 < to && text[i + 2] >= '0' && text[i + 2] <= '9'))) i++;
            sentence.push_back({"0", "0", {}, {}, fnv("0", 1), fnv("0", 1)});
            continue;
        }
        if (c == '\'') { endWord(); afterApostrophe = !sentence.empty() && i > from && text[i - 1] != ' '; continue; }
        endWord();
        afterApostrophe = false;
        if (strchr(".!?;:\"\n", c)) endSentence();
    }
    endSentence();
}

int main(int argc, char** argv) {
    int epochs = getenv("EPOCHS") ? atoi(getenv("EPOCHS")) : 2;
    float rate = getenv("RATE") ? atof(getenv("RATE")) : 0.2f;
    if (getenv("BITS")) bits = atoi(getenv("BITS"));
    if (getenv("KEEP")) keep = atof(getenv("KEEP"));
    const int threads = 8;
    mask = (1ull << bits) - 1;
    weights.assign(1ull << bits, 0);
    squares.assign(1ull << bits, 0);

    std::ifstream table(argv[1], std::ios::binary);
    string raw((std::istreambuf_iterator<char>(table)), {});
    uint32_t words;
    memcpy(&words, &raw[8], 4);
    for (uint32_t i = 0; i < words; i++) {
        uint64_t h;
        memcpy(&h, &raw[16 + i * 9], 8);
        frequencies[h] = raw[16 + i * 9 + 8];
    }

    struct Part { int file; size_t from, to; bool held; };
    vector<string> texts;
    vector<Part> parts;
    for (int a = 3; a < argc; a++) {
        std::ifstream in(argv[a], std::ios::binary);
        texts.emplace_back((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
        const string& t = texts.back();
        bool everyday = strstr(argv[a], "tur_sentences") != nullptr;
        size_t from = 0;
        for (int n = 0; from < t.size(); n++) {
            size_t to = t.find('\n', std::min(t.size() - 1, from + (1 << 20)));
            to = to == string::npos ? t.size() : to + 1;
            bool held = n % 100 == 50;
            // Everyday sentences are few but closest to what people type.
            for (int copy = 0; copy < (everyday && !held ? 3 : 1); copy++) parts.push_back({a - 3, from, to, held});
            from = to;
        }
    }
    uint64_t seed = 7;
    for (size_t i = parts.size(); i > 1; i--) {
        seed = seed * 6364136223846793005ull + 1442695040888963407ull;
        std::swap(parts[i - 1], parts[(seed >> 33) % i]);
    }

    auto pass = [&](int epoch, const char* name) {
        bool train = epoch < epochs;
        std::atomic<size_t> next{0};
        vector<Tally> tallies(threads), suffixTallies(threads);
        vector<std::thread> pool;
        for (int t = 0; t < threads; t++) pool.emplace_back([&, t] {
            std::unordered_map<string, Group> cache, suffixCache;
            uint64_t random = 1 + t + epoch * 100;
            for (size_t i; (i = next++) < parts.size();) {
                if (parts[i].held == train) continue;
                float r = rate * (1 - 0.9f * (epoch + float(i) / parts.size()) / epochs);
                sentences(texts[parts[i].file], parts[i].from, parts[i].to,
                          [&](const vector<Word>& s) { learn(s, train, r, cache, suffixCache, random, tallies[t], suffixTallies[t]); });
            }
        });
        for (auto& t : pool) t.join();
        Tally sum;
        for (auto& t : tallies) { sum.examples += t.examples; sum.right += t.right; sum.prior += t.prior; sum.loss += t.loss; }
        printf("%s %d: %ld examples, right %.3f%%, loss %.4f", name, epoch, sum.examples,
               100.0 * sum.right / sum.examples, sum.loss / sum.examples);
        if (!train) printf(", always the most common spelling %.3f%%", 100.0 * sum.prior / sum.examples);
        long unclear = 0, clear = 0, right = 0;
        for (auto& t : suffixTallies) { unclear += t.unclear; clear += t.examples; right += t.right; }
        printf("; suffixes: %ld clear, right %.2f%%, %ld unclear\n", clear, 100.0 * right / clear, unclear);
        fflush(stdout);
    };
    for (int epoch = 0; epoch < epochs; epoch++) pass(epoch, "epoch");
    pass(epochs, "held out");

    // One byte per weight, finer near zero: `limit * (q / 127)^2` with the sign of `q`.
    float limit = 0;
    for (float w : weights) limit = std::max(limit, std::fabs(w));
    vector<int8_t> stored;
    for (float& w : weights) {
        stored.push_back((int8_t)std::copysign(std::lround(127 * std::sqrt(std::fabs(w) / limit)), w));
        w = std::copysign(limit * stored.back() / 127.f * stored.back() / 127.f, w);
    }
    pass(epochs, "stored");

    // 16-byte header: "TZCX", version (UInt16), bits (UInt16), limit (Float32), zero; then the weights.
    string out("TZCX");
    uint16_t version = 1, size = bits;
    uint32_t zero = 0;
    out.append((char*)&version, 2).append((char*)&size, 2).append((char*)&limit, 4).append((char*)&zero, 4);
    out.append((char*)stored.data(), stored.size());
    std::ofstream(argv[2], std::ios::binary) << out;
    printf("largest weight %.3f\n", limit);
}
