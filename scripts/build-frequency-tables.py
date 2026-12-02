#!/usr/bin/env python3
"""Builds compact domain-weighted Turkish unigram and quantized bigram frequency tables (tr_freq.bin).

Sources (100% open-licensed: CC BY 4.0 & CC BY 2.0 FR):
    Leipzig Corpora Collection (Wortschatz Leipzig), CC BY 4.0:
      - tur_wikipedia_2021_1M.tar.gz   (domain: wikipedia, weight: 0.20)
      - tur_news_2020_1M.tar.gz        (domain: news, combined weight: 0.35)
      - tur_news_2022_1M.tar.gz        (domain: news)
      - tur_news_2023_1M.tar.gz        (domain: news)
      - tur_news_2024_1M.tar.gz        (domain: news)
      - tur_mixed_2014_1M.tar.gz       (domain: mixed, weight: 0.25)
    Tatoeba, CC BY 2.0 FR:
      - tur_sentences.tsv.bz2          (domain: tatoeba, weight: 0.20)

Usage:
    ./scripts/fetch-corpora.sh --output-dir /tmp/titiz-v120-corpora
    python3 scripts/build-frequency-tables.py --input-dir /tmp/titiz-v120-corpora
"""

from __future__ import annotations

import argparse
import bz2
from collections import Counter, defaultdict
from dataclasses import dataclass
import json
import math
from pathlib import Path
import re
import struct
import tarfile
import unicodedata

ROOT = Path(__file__).resolve().parent.parent
RESOURCES_DIR = ROOT / "Sources" / "TitizCore" / "Resources"

MAGIC = b"TZFQ"
FORMAT_VERSION = 1

UNIGRAM_MIN_LOG10 = -8.0
UNIGRAM_MAX_LOG10 = -1.0
BIGRAM_MIN_LOG10 = -6.0
BIGRAM_MAX_LOG10 = 0.0
SMOOTHING_ALPHA = 0.5
SMOOTHING_VOCAB = 100.0

FNV1A_OFFSET_BASIS = 14695981039346656037
FNV1A_PRIME = 1099511628211

TR_LOWER_TRANS = str.maketrans(
    {
        "I": "ı",
        "İ": "i",
        "Ç": "ç",
        "Ğ": "ğ",
        "Ö": "ö",
        "Ş": "ş",
        "Ü": "ü",
        **{chr(c): chr(c + 32) for c in range(ord("A"), ord("Z") + 1) if chr(c) != "I"},
    }
)

ASCII_FOLD_TRANS = str.maketrans(
    {
        "ç": "c",
        "ğ": "g",
        "ı": "i",
        "ö": "o",
        "ş": "s",
        "ü": "u",
    }
)

TOKEN_RE = re.compile(r"[A-Za-zÇĞIİÖŞÜçğıöşü]+")
TR_DIACRITICS = frozenset("çğıöşü")

# High-frequency ASCII-corrupted Turkish words indicating a sentence typed without Turkish diacritics.
ASCII_CORRUPTED_MARKERS = frozenset(
    {
        "cok",
        "icin",
        "degil",
        "cunku",
        "yarin",
        "guzel",
        "turkiye",
        "tesekkurler",
        "gorusuruz",
        "disari",
        "calismak",
        "ogrenci",
        "geldimi",
        "varmi",
        "hersey",
        "birsey",
    }
)

QUESTION_CLITICS = frozenset(
    {
        "mi", "mı", "mu", "mü",
        "miyim", "mıyım", "muyum", "müyüm",
        "misin", "mısın", "musun", "müsün",
        "miyiz", "mıyız", "muyuz", "müyüz",
        "misiniz", "mısınız", "musunuz", "müsünüz",
        "miydi", "mıydı", "muydu", "müydü",
        "miydim", "mıydım", "muydum", "müydüm",
        "miydin", "mıydın", "muydun", "müydün",
        "miydik", "mıydık", "muyduk", "müydük",
        "miydiniz", "mıydınız", "muydunuz", "müydünüz",
        "miydiler", "mıydılar", "muydular", "müydüler",
        "miymiş", "mıymış", "muymuş", "müymüş",
        "miyse", "mıysa", "muysa", "müyse",
        "midir", "mıdır", "mudur", "müdür",
    }
)

DOMAIN_WEIGHTS: dict[str, float] = {
    "wikipedia": 0.22,
    "news": 0.45,
    "mixed": 0.23,
    "tatoeba": 0.10,
}


@dataclass(frozen=True)
class CorpusSpec:
    name: str
    filename: str
    domain: str
    kind: str  # "leipzig_tar" or "tatoeba_bz2"
    url: str
    license: str


CORPUS_SPECS: list[CorpusSpec] = [
    CorpusSpec(
        name="Leipzig Corpora Collection — tur_wikipedia_2021_1M",
        filename="tur_wikipedia_2021_1M.tar.gz",
        domain="wikipedia",
        kind="leipzig_tar",
        url="https://downloads.wortschatz-leipzig.de/corpora/tur_wikipedia_2021_1M.tar.gz",
        license="CC BY 4.0",
    ),
    CorpusSpec(
        name="Leipzig Corpora Collection — tur_news_2020_1M",
        filename="tur_news_2020_1M.tar.gz",
        domain="news",
        kind="leipzig_tar",
        url="https://downloads.wortschatz-leipzig.de/corpora/tur_news_2020_1M.tar.gz",
        license="CC BY 4.0",
    ),
    CorpusSpec(
        name="Leipzig Corpora Collection — tur_news_2022_1M",
        filename="tur_news_2022_1M.tar.gz",
        domain="news",
        kind="leipzig_tar",
        url="https://downloads.wortschatz-leipzig.de/corpora/tur_news_2022_1M.tar.gz",
        license="CC BY 4.0",
    ),
    CorpusSpec(
        name="Leipzig Corpora Collection — tur_news_2023_1M",
        filename="tur_news_2023_1M.tar.gz",
        domain="news",
        kind="leipzig_tar",
        url="https://downloads.wortschatz-leipzig.de/corpora/tur_news_2023_1M.tar.gz",
        license="CC BY 4.0",
    ),
    CorpusSpec(
        name="Leipzig Corpora Collection — tur_news_2024_1M",
        filename="tur_news_2024_1M.tar.gz",
        domain="news",
        kind="leipzig_tar",
        url="https://downloads.wortschatz-leipzig.de/corpora/tur_news_2024_1M.tar.gz",
        license="CC BY 4.0",
    ),
    CorpusSpec(
        name="Leipzig Corpora Collection — tur_mixed_2014_1M",
        filename="tur_mixed_2014_1M.tar.gz",
        domain="mixed",
        kind="leipzig_tar",
        url="https://downloads.wortschatz-leipzig.de/corpora/tur_mixed_2014_1M.tar.gz",
        license="CC BY 4.0",
    ),
    CorpusSpec(
        name="Tatoeba Turkish Sentences — tur_sentences.tsv.bz2",
        filename="tur_sentences.tsv.bz2",
        domain="tatoeba",
        kind="tatoeba_bz2",
        url="https://downloads.tatoeba.org/exports/per_language/tur/tur_sentences.tsv.bz2",
        license="CC BY 2.0 FR",
    ),
]


def turkish_lower(text: str) -> str:
    return unicodedata.normalize("NFC", text).translate(TR_LOWER_TRANS)


def ascii_fold_lower(word: str) -> str:
    return word.translate(ASCII_FOLD_TRANS)


def fnv1a_64(text: str) -> int:
    h = FNV1A_OFFSET_BASIS
    for byte in text.encode("utf-8"):
        h ^= byte
        h = (h * FNV1A_PRIME) & 0xFFFFFFFFFFFFFFFF
    return h


def quantize(value: float, min_val: float, max_val: float) -> int:
    clamped = min(max(value, min_val), max_val)
    scaled = (clamped - min_val) / (max_val - min_val) * 255.0
    return int(round(scaled))


def dequantize(q: int, min_val: float, max_val: float) -> float:
    return min_val + (q / 255.0) * (max_val - min_val)


def is_clean_turkish_sentence(tokens: list[str]) -> bool:
    """Two-stage ASCII-corrupted sentence filter to prevent ASCII typos from polluting frequencies."""
    for tok in tokens:
        if tok in ASCII_CORRUPTED_MARKERS:
            return False

    if len(tokens) >= 6:
        total_chars = 0
        diacritic_chars = 0
        for tok in tokens:
            total_chars += len(tok)
            for ch in tok:
                if ch in TR_DIACRITICS:
                    diacritic_chars += 1
        if total_chars > 0 and (diacritic_chars / total_chars) < 0.02:
            return False

    return True


def iter_leipzig_sentences(tar_path: Path):
    with tarfile.open(tar_path, "r:gz") as tf:
        sent_member = next((m for m in tf.getmembers() if m.name.endswith("-sentences.txt")), None)
        if sent_member is None:
            raise FileNotFoundError(f"No *-sentences.txt inside {tar_path}")
        stream = tf.extractfile(sent_member)
        assert stream is not None
        for raw_line in stream:
            line = raw_line.decode("utf-8", errors="ignore").rstrip("\r\n")
            if "\t" in line:
                _, sentence = line.split("\t", 1)
            else:
                sentence = line
            yield sentence


def iter_tatoeba_sentences(bz2_path: Path):
    with bz2.open(bz2_path, "rt", encoding="utf-8", errors="ignore") as f:
        for line in f:
            parts = line.rstrip("\r\n").split("\t")
            if len(parts) >= 3:
                yield parts[2]


def process_corpus(
    spec: CorpusSpec,
    path: Path,
    unigrams: Counter[str],
    bigrams: Counter[tuple[str, str]],
) -> tuple[int, int, int]:
    kept_sentences = 0
    filtered_sentences = 0
    tokens_count = 0

    iterator = iter_leipzig_sentences(path) if spec.kind == "leipzig_tar" else iter_tatoeba_sentences(path)
    for sentence in iterator:
        tokens = [turkish_lower(m.group(0)) for m in TOKEN_RE.finditer(sentence)]
        if not tokens:
            continue
        if not is_clean_turkish_sentence(tokens):
            filtered_sentences += 1
            continue
        kept_sentences += 1
        tokens_count += len(tokens)
        unigrams.update(tokens)
        for idx in range(len(tokens) - 1):
            bigrams[(tokens[idx], tokens[idx + 1])] += 1

    return kept_sentences, filtered_sentences, tokens_count


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Build compact domain-weighted Turkish unigram + quantized bigram frequency table."
    )
    parser.add_argument("--input-dir", type=Path, required=True, help="Directory containing downloaded corpora.")
    parser.add_argument("--max-unigrams", type=int, default=250_000)
    parser.add_argument("--max-bigrams", type=int, default=900_000)
    args = parser.parse_args()

    en_path = RESOURCES_DIR / "en_common_tech.txt"
    if not en_path.exists():
        raise FileNotFoundError(f"Missing {en_path}; run scripts/build-character-assets.py first.")
    english_words = {line.strip() for line in en_path.read_text(encoding="utf-8").splitlines() if line.strip()}

    domain_unigrams: dict[str, Counter[str]] = defaultdict(Counter)
    domain_bigrams: dict[str, Counter[tuple[str, str]]] = defaultdict(Counter)
    domain_tokens: dict[str, int] = defaultdict(int)

    corpus_meta: list[dict[str, object]] = []
    total_kept_sentences = 0
    total_filtered_sentences = 0
    total_tokens = 0

    for spec in CORPUS_SPECS:
        path = args.input_dir / spec.filename
        if not path.exists():
            raise FileNotFoundError(
                f"Missing {path}; run ./scripts/fetch-corpora.sh --output-dir {args.input_dir} first."
            )
        kept, filtered, tok_cnt = process_corpus(
            spec,
            path,
            domain_unigrams[spec.domain],
            domain_bigrams[spec.domain],
        )
        domain_tokens[spec.domain] += tok_cnt
        total_kept_sentences += kept
        total_filtered_sentences += filtered
        total_tokens += tok_cnt
        corpus_meta.append(
            {
                "name": spec.name,
                "domain": spec.domain,
                "url": spec.url,
                "license": spec.license,
                "keptSentences": kept,
                "filteredSentences": filtered,
                "tokens": tok_cnt,
            }
        )
        print(
            f"Processed {spec.filename} [{spec.domain}]: "
            f"{kept:,} kept, {filtered:,} filtered, {tok_cnt:,} tokens"
        )

    # Combine domains using normalized domain weights scaled to total_tokens.
    weighted_unigrams: dict[str, float] = defaultdict(float)
    weighted_bigrams: dict[tuple[str, str], float] = defaultdict(float)

    for domain, weight in DOMAIN_WEIGHTS.items():
        d_tokens = domain_tokens[domain]
        if d_tokens == 0:
            continue
        scale = weight * (float(total_tokens) / float(d_tokens))
        print(f"Domain '{domain}': {d_tokens:,} tokens -> weight {weight:.2f} (scale {scale:.4f})")

        for w, c in domain_unigrams[domain].items():
            if c >= 2:
                weighted_unigrams[w] += c * scale
        # Prune singleton bigrams per domain before merging to keep memory bounded on 6.7M sentences.
        for pair, c in domain_bigrams[domain].items():
            if c >= 2:
                weighted_bigrams[pair] += c * scale

        # Free domain counters immediately to keep peak RAM low.
        domain_unigrams[domain].clear()
        domain_bigrams[domain].clear()

    sorted_weighted_uni = sorted(weighted_unigrams.items(), key=lambda kv: -kv[1])
    kept_unigrams = dict(sorted_weighted_uni[: args.max_unigrams])

    folded_groups: dict[str, set[str]] = defaultdict(set)
    for w in kept_unigrams:
        folded_groups[ascii_fold_lower(w)].add(w)

    ambiguous_words: set[str] = set()
    for w in kept_unigrams:
        folded = ascii_fold_lower(w)
        if len(folded_groups[folded]) >= 2 or folded in english_words:
            ambiguous_words.add(w)

    eligible_bigrams = [
        (pair, score)
        for pair, score in weighted_bigrams.items()
        if pair[0] in kept_unigrams
        and pair[1] in kept_unigrams
        and (pair[0] in ambiguous_words or pair[1] in ambiguous_words or pair[1] in QUESTION_CLITICS)
    ]
    eligible_bigrams.sort(key=lambda kv: -kv[1])
    kept_bigrams = eligible_bigrams[: args.max_bigrams]

    # Deduplicate by FNV-1a 64-bit hash (highest weighted score wins on any collision)
    unigram_table: dict[int, int] = {}
    for w, score in sorted(kept_unigrams.items(), key=lambda kv: -kv[1]):
        h = fnv1a_64(w)
        if h not in unigram_table:
            log_p = math.log10(score / float(total_tokens))
            unigram_table[h] = quantize(log_p, UNIGRAM_MIN_LOG10, UNIGRAM_MAX_LOG10)

    bigram_table: dict[int, int] = {}
    for (w1, w2), score in kept_bigrams:
        h = fnv1a_64(f"{w1}\t{w2}")
        if h not in bigram_table:
            denom = kept_unigrams[w1] + SMOOTHING_ALPHA * SMOOTHING_VOCAB
            cond_log_p = math.log10((score + SMOOTHING_ALPHA) / denom)
            bigram_table[h] = quantize(cond_log_p, BIGRAM_MIN_LOG10, BIGRAM_MAX_LOG10)

    sorted_unigrams = sorted(unigram_table.items(), key=lambda kv: kv[0])
    sorted_bigrams = sorted(bigram_table.items(), key=lambda kv: kv[0])

    bin_path = RESOURCES_DIR / "tr_freq.bin"
    with bin_path.open("wb") as f:
        f.write(struct.pack("<4sHHII", MAGIC, FORMAT_VERSION, 0, len(sorted_unigrams), len(sorted_bigrams)))
        for h, q in sorted_unigrams:
            f.write(struct.pack("<QB", h, q))
        for h, q in sorted_bigrams:
            f.write(struct.pack("<QB", h, q))

    def lookup_uni(word: str) -> float:
        q = unigram_table.get(fnv1a_64(word))
        return dequantize(q, UNIGRAM_MIN_LOG10, UNIGRAM_MAX_LOG10) if q is not None else -8.2

    def lookup_bi(w1: str, w2: str) -> float | None:
        q = bigram_table.get(fnv1a_64(f"{w1}\t{w2}"))
        return round(dequantize(q, BIGRAM_MIN_LOG10, BIGRAM_MAX_LOG10), 4) if q is not None else None

    sanity_checks = {
        "yarın_uni": round(lookup_uni("yarın"), 3),
        "yarin_uni": round(lookup_uni("yarin"), 3),
        "iş_uni": round(lookup_uni("iş"), 3),
        "is_uni": round(lookup_uni("is"), 3),
        "akşam_uni": round(lookup_uni("akşam"), 3),
        "aksam_uni": round(lookup_uni("aksam"), 3),
        "dün_uni": round(lookup_uni("dün"), 3),
        "dun_uni": round(lookup_uni("dun"), 3),
        "hazır_uni": round(lookup_uni("hazır"), 3),
        "hazir_uni": round(lookup_uni("hazir"), 3),
        "şok_uni": round(lookup_uni("şok"), 3),
        "sok_uni": round(lookup_uni("sok"), 3),
        "işe_uni": round(lookup_uni("işe"), 3),
        "ise_uni": round(lookup_uni("ise"), 3),
        "işim_uni": round(lookup_uni("işim"), 3),
        "isim_uni": round(lookup_uni("isim"), 3),
        "işe|gittim_bi": lookup_bi("işe", "gittim"),
        "ise|gittim_bi": lookup_bi("ise", "gittim"),
        "işim|var_bi": lookup_bi("işim", "var"),
        "isim|var_bi": lookup_bi("isim", "var"),
        "güzel|ise_bi": lookup_bi("güzel", "ise"),
        "güzel|işe_bi": lookup_bi("güzel", "işe"),
        "üç|gün_bi": lookup_bi("üç", "gün"),
        "iç|işleri_bi": lookup_bi("iç", "işleri"),
        "on|üç_bi": lookup_bi("on", "üç"),
        "yüz|yıl_bi": lookup_bi("yüz", "yıl"),
        "doğru|mu_bi": lookup_bi("doğru", "mu"),
        "kötü|mü_bi": lookup_bi("kötü", "mü"),
        "iyi|mi_bi": lookup_bi("iyi", "mi"),
        "yeterli|mi_bi": lookup_bi("yeterli", "mi"),
        "basın_uni": round(lookup_uni("basın"), 3),
    }

    meta = {
        "formatVersion": FORMAT_VERSION,
        "hashAlgorithm": "FNV-1a-64-UTF8",
        "domainWeights": DOMAIN_WEIGHTS,
        "corpora": corpus_meta,
        "totalKeptSentences": total_kept_sentences,
        "totalFilteredSentences": total_filtered_sentences,
        "totalTokens": total_tokens,
        "unigramCount": len(sorted_unigrams),
        "bigramCount": len(sorted_bigrams),
        "binarySizeBytes": bin_path.stat().st_size,
        "quantization": {
            "unigramMinLog10": UNIGRAM_MIN_LOG10,
            "unigramMaxLog10": UNIGRAM_MAX_LOG10,
            "bigramMinLog10": BIGRAM_MIN_LOG10,
            "bigramMaxLog10": BIGRAM_MAX_LOG10,
            "bigramSmoothingAlpha": SMOOTHING_ALPHA,
            "bigramSmoothingVocab": SMOOTHING_VOCAB,
        },
        "sanityChecks": sanity_checks,
    }

    meta_path = RESOURCES_DIR / "tr_freq_meta.json"
    meta_path.write_text(json.dumps(meta, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    print(
        f"Wrote {bin_path}: {len(sorted_unigrams):,} unigrams, {len(sorted_bigrams):,} bigrams "
        f"({bin_path.stat().st_size / (1024 * 1024):.2f} MiB)"
    )
    print("Sanity checks:", json.dumps(sanity_checks, ensure_ascii=False))


if __name__ == "__main__":
    main()
