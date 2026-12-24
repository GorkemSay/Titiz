// Trains Sources/TitizCore/Resources/letter_model.bin: how a word that nobody listed is probably spelled.
//
//   clang++ -O3 -std=c++17 scripts/train-letter-model.cpp -o <program>
//   <program> Sources/TitizCore/Resources/letter_model.bin <texts>/*.txt     (texts: see train-context-model.cpp)
//
// Goes through a word from left to right and decides for each `c g i o s u` whether it is `ç ğ ı ö ş ü`, from the
// ASCII letters around it and the vowels chosen so far. The features must match LetterModel.swift. The file holds
// hashed weights only: no words and no text.

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iterator>
#include <random>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

using std::string;
using std::vector;

static const int bits = 21, epochs = 8, threads = 8;
static const uint64_t mask = (1ull << bits) - 1;
static vector<float> weights(1 << bits), squares(1 << bits);

static uint64_t mix(uint64_t a, uint64_t b) {
    uint64_t h = (a ^ (b * 0x9E3779B97F4A7C15ull)) * 0xBF58476D1CE4E5B9ull;
    h ^= h >> 29;
    h *= 0x94D049BB133111EBull;
    return h ^ (h >> 32);
}

// A word as folded letters `a-z` and, for each, whether it carries a Turkish mark. Other letters become `?`.
struct Entry { string folded; vector<bool> marked; bool capitalized; double weight; bool held; };

static bool canChange(char c) { return strchr("cgiosu", c) != nullptr; }
static bool isVowel(char c) { return strchr("aeiou", c) != nullptr; }

// {letters to the left, letters to the right}
static const int windows[][2] = {{0, 2}, {2, 0}, {1, 1}, {0, 3}, {3, 0}, {1, 2}, {2, 1}, {2, 2}, {1, 3}, {3, 1}, {0, 5},
                                 {5, 0}, {3, 2}, {2, 3}, {3, 3}, {1, 5}, {5, 1}, {4, 2}, {2, 4}, {4, 4}, {6, 6}};
static const int count = sizeof(windows) / sizeof(windows[0]) + 6;

// `vowel1` and `vowel2` are the last vowels chosen, as 2 * letter + marked, or 0.
static void features(const string& padded, int at, uint64_t vowel1, uint64_t vowel2, bool capitalized, uint64_t* out) {
    int n = 0;
    auto window = [&](int left, int right) {
        uint64_t h = left * 16 + right;
        for (int i = at - left; i <= at + right; i++) {
            char c = i < 0 || i >= (int)padded.size() ? '_' : padded[i];
            h = mix(h, (uint8_t)c);
        }
        return h;
    };
    for (auto& w : windows) out[n++] = window(w[0], w[1]) & mask;
    uint64_t near = window(1, 1), after = window(0, 3), letter = window(0, 0);
    out[n++] = mix(mix(letter, vowel1), 1001) & mask;
    out[n++] = mix(mix(near, vowel1), 1002) & mask;
    out[n++] = mix(mix(after, vowel1), 1003) & mask;
    out[n++] = mix(mix(mix(near, vowel1), vowel2), 1004) & mask;
    out[n++] = mix(mix(window(2, 2), vowel1), 1005) & mask;
    out[n++] = mix(mix(near, capitalized), 1006) & mask;
}

static double logOdds(const uint64_t* f) {
    double z = 0;
    for (int i = 0; i < count; i++) z += weights[f[i]];
    return z;
}

struct State { vector<bool> marked; uint64_t vowel1 = 0, vowel2 = 0; double score = 0; };

static void advance(State& s, char c, bool mark) {
    s.marked.push_back(mark);
    if (isVowel(c)) { s.vowel2 = s.vowel1; s.vowel1 = 2 * (uint8_t)c + mark; }
}

static vector<bool> decode(const Entry& e) {
    string padded = "^" + e.folded + "$";
    vector<State> beam(1);
    for (int i = 0; i < (int)e.folded.size(); i++) {
        vector<State> next;
        for (State& s : beam) {
            if (!canChange(e.folded[i])) { advance(s, e.folded[i], false); next.push_back(s); continue; }
            uint64_t f[count];
            features(padded, i + 1, s.vowel1, s.vowel2, e.capitalized, f);
            double z = logOdds(f);
            for (bool mark : {false, true}) {
                State t = s;
                t.score -= std::log1p(std::exp(mark ? -z : z));
                advance(t, e.folded[i], mark);
                next.push_back(t);
            }
        }
        std::sort(next.begin(), next.end(), [](const State& a, const State& b) { return a.score > b.score; });
        if (next.size() > 8) next.resize(8);
        beam = next;
    }
    return beam[0].marked;
}

static void learn(const Entry& e, float rate) {
    string padded = "^" + e.folded + "$";
    State s;
    for (int i = 0; i < (int)e.folded.size(); i++) {
        if (canChange(e.folded[i])) {
            uint64_t f[count];
            features(padded, i + 1, s.vowel1, s.vowel2, e.capitalized, f);
            double error = (1 / (1 + std::exp(-logOdds(f))) - e.marked[i]) * e.weight;
            if (std::fabs(error) > 1e-3) for (int k = 0; k < count; k++) {
                float g = error + 1e-5f * weights[f[k]];
                squares[f[k]] += g * g;
                weights[f[k]] -= rate * g / std::sqrt(squares[f[k]] + 1.0f);
            }
        }
        advance(s, e.folded[i], e.marked[i]);
    }
}

static void readWords(const char* path, std::unordered_map<string, int>& words) {
    std::ifstream in(path, std::ios::binary);
    string t((std::istreambuf_iterator<char>(in)), {});
    string word;
    // Lowercase letters with marks written in capitals (`C` = ç); a leading `+` tells that the word was capitalized.
    bool capital = false, first = true, startsSentence = true, unusable = false;
    auto end = [&] {
        // Capitals at the beginning of a sentence say nothing.
        if (word.size() >= 3 && !unusable && !(capital && startsSentence)) words[(capital ? "+" : "-") + word]++;
        if (!word.empty()) startsSentence = false;
        word.clear();
        first = true;
        unusable = false;
    };
    auto add = [&](char c, bool isCapital) {
        if (first) capital = isCapital; else if (isCapital) unusable = true;
        first = false;
        word += c;
    };
    for (size_t i = 0; i < t.size(); i++) {
        uint8_t c = t[i];
        if (c >= 'a' && c <= 'z') add(c, false);
        else if (c == 'I') add('I', true);
        else if (c >= 'A' && c <= 'Z') add(c + 32, true);
        else if (c >= 0xC3 && c <= 0xC5 && i + 1 < t.size()) {
            switch (c << 8 | (uint8_t)t[++i]) {
                case 0xC387: add('C', true); break;
                case 0xC3A7: add('C', false); break;
                case 0xC49E: add('G', true); break;
                case 0xC49F: add('G', false); break;
                case 0xC4B0: add('i', true); break;
                case 0xC4B1: add('I', false); break;
                case 0xC396: add('O', true); break;
                case 0xC3B6: add('O', false); break;
                case 0xC59E: add('S', true); break;
                case 0xC59F: add('S', false); break;
                case 0xC39C: add('U', true); break;
                case 0xC3BC: add('U', false); break;
                default: add('?', false);
            }
        } else {
            // Skips suffixes after an apostrophe: they depend on the word before them.
            end();
            if (c == '\'' && i > 0 && t[i - 1] != ' ') while (i + 1 < t.size() && !strchr(" \n.,;:!?\")", t[i + 1])) i++;
            if (strchr(".!?:;\"\n", c)) startsSentence = true;
        }
    }
    end();
}

int main(int argc, char** argv) {
    vector<std::unordered_map<string, int>> parts(argc - 2);
    std::atomic<int> next{0};
    vector<std::thread> pool;
    for (int t = 0; t < threads; t++) pool.emplace_back([&] {
        for (int i; (i = next++) < argc - 2;) readWords(argv[i + 2], parts[i]);
    });
    for (auto& t : pool) t.join();
    std::unordered_map<string, int> words;
    for (auto& part : parts) { for (auto& [w, n] : part) words[w] += n; part.clear(); }

    // Words typed without Turkish characters are far rarer than their correct form.
    std::unordered_map<string, int> most;
    auto fold = [](const string& w) { string f = w.substr(1); for (char& c : f) if (c >= 'A' && c <= 'Z') c += 32; return f; };
    for (auto& [w, n] : words) { int& m = most[fold(w)]; m = std::max(m, n); }
    vector<Entry> entries;
    for (auto& [w, n] : words) {
        string folded = fold(w);
        if (n < 2 || n * 30 < most[folded] || folded.size() > 30) continue;
        Entry e{folded, {}, w[0] == '+', std::min(3.0, std::pow(n, 0.25)), false};
        for (size_t i = 1; i < w.size(); i++) e.marked.push_back(w[i] >= 'A' && w[i] <= 'Z');
        e.held = std::hash<string>()(folded) % 50 == 0;
        if (std::any_of(folded.begin(), folded.end(), canChange)) entries.push_back(e);
    }
    std::mt19937 random(5);
    std::sort(entries.begin(), entries.end(), [](const Entry& a, const Entry& b) {
        return a.folded != b.folded ? a.folded < b.folded : a.marked != b.marked ? a.marked < b.marked : a.capitalized < b.capitalized;
    });
    std::shuffle(entries.begin(), entries.end(), random);
    printf("%zu words\n", entries.size());

    for (int epoch = 0; epoch < epochs; epoch++) {
        pool.clear();
        for (int t = 0; t < threads; t++) pool.emplace_back([&, t] {
            for (size_t i = t; i < entries.size(); i += threads)
                if (!entries[i].held) learn(entries[i], 0.3f * (1 - 0.9f * epoch / epochs));
        });
        for (auto& t : pool) t.join();
    }

    float limit = 0;
    for (float w : weights) limit = std::max(limit, std::fabs(w));
    vector<int8_t> stored;
    for (float& w : weights) {
        stored.push_back((int8_t)std::copysign(std::lround(127 * std::sqrt(std::fabs(w) / limit)), w));
        w = std::copysign(limit * stored.back() / 127.f * stored.back() / 127.f, w);
    }
    long right[2] = {}, all[2] = {};
    for (const Entry& e : entries) if (e.held) { all[e.capitalized]++; right[e.capitalized] += decode(e) == e.marked; }
    printf("unseen words right: %.2f%% of %ld in lowercase, %.2f%% of %ld names\n", 100.0 * right[0] / all[0], all[0],
           100.0 * right[1] / all[1], all[1]);

    string out("TZLT");
    uint16_t version = 1, size = bits;
    uint32_t zero = 0;
    out.append((char*)&version, 2).append((char*)&size, 2).append((char*)&limit, 4).append((char*)&zero, 4);
    out.append((char*)stored.data(), stored.size());
    std::ofstream(argv[1], std::ios::binary) << out;
}
