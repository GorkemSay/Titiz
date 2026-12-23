#!/usr/bin/env python3
"""Local held-out evaluation for Titiz.

Builds a corpus from the Turkish and English UI strings installed with macOS, strips the Turkish
characters, runs TitizEval over it and compares the result with the original text. None of this text
was used to build tr_freq.bin or to tune the engine.

The strings belong to Apple, so they are cached under scripts/.cache/ (gitignored) and must never be
committed. Only aggregate scores are stored, in Datasets/heldout_baseline.json.

The corpus is split by hash: failures are only ever listed for the "dev" half (--show). The "test"
half reports aggregate numbers only and is the one to quote.

  swift build -c release --product TitizEval
  python3 scripts/heldout-eval.py                    # score and compare with the baseline
  python3 scripts/heldout-eval.py --show 30          # also list the most common dev failures
  python3 scripts/heldout-eval.py --update-baseline  # record the current scores
"""

import argparse
import collections
import concurrent.futures
import hashlib
import json
import os
import plistlib
import re
import subprocess
import sys
import unicodedata
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CACHE = ROOT / "scripts/.cache/heldout_macos.json"
BASELINE = ROOT / "Datasets/heldout_baseline.json"
PROBES = ROOT / "Datasets/name_probes.json"
BINARY = ROOT / ".build/release/TitizEval"
PROPER_NAMES = Path("/usr/share/dict/propernames")
SEARCH_ROOTS = (
    "/System/Library/Frameworks",
    "/System/Library/PrivateFrameworks",
    "/System/Library/CoreServices",
    "/System/Applications",
)
LIMIT_TR, LIMIT_EN = 10_000, 5_000  # sentences per split

FOLD = str.maketrans("çğışöüÇĞİŞÖÜ", "cgisouCGISOU")
WORD = re.compile(r"[^\W\d_]+")
TURKISH = re.compile("[çğışöüÇĞİŞÖÜ]")
# Placeholders, markup, quotes and links are Tier 0 material, not prose.
UNUSABLE = re.compile(r"[%{}<>\\$@“”\"^\r\u2028\u2029\x0b\x0c\x85]|https?:")
# Turkish names that /usr/share/dict/propernames lists in ASCII form; restoring them is correct.
NOT_FOREIGN = {"Irfan"}
NAME_TEMPLATES = (
    "Dün akşam {} hakkında uzun uzun konuştuk.",
    "dun aksam {} hakkinda uzun uzun konustuk",
    "{} dun eve geldi ve cok yoruldu.",
)
TURKISH_NAME_TEMPLATES = ("Dun aksam {} hakkinda uzun uzun konustuk.", "{} hakkinda konustuk.")

# metric -> True when higher is better
METRICS = {
    "recall": True,
    "precision": True,
    "sentenceExact": True,
    "turkishCorrupted": False,
    "englishCorrupted": False,
    "suggestionsPer100Words": False,
    "foreignNamesDamaged": False,
    "turkishNamesMissed": False,
    "turkishSuffixesMissed": False,
    "numericSuffixesMissed": False,
    "spellingLinesChanged": False,
    "combinedLinesChanged": False,
}


def collect(value, sink):
    if isinstance(value, str):
        for line in value.split("\n"):
            line = unicodedata.normalize("NFC", line.strip())
            if 5 <= len(line.split()) <= 40 and not UNUSABLE.search(line):
                sink.add(line)
    elif isinstance(value, dict):
        for child in value.values():
            collect(child, sink)


def digest(text):
    return hashlib.sha256(text.encode()).hexdigest()


def build_corpus():
    turkish, english = set(), set()
    for root in SEARCH_ROOTS:
        for folder, _, files in os.walk(root):
            for name in files:
                if not name.endswith(".loctable"):
                    continue
                try:
                    with open(os.path.join(folder, name), "rb") as handle:
                        table = plistlib.load(handle)
                except Exception:
                    continue
                collect(table.get("tr", {}), turkish)
                collect(table.get("en", {}), english)

    turkish = {line for line in turkish if TURKISH.search(line)}
    corpus = {}
    for language, lines, limit in (("tr", turkish, LIMIT_TR), ("en", english, LIMIT_EN)):
        ordered = sorted(lines, key=digest)
        for split, parity in (("dev", 0), ("test", 1)):
            corpus[f"{language}-{split}"] = [x for x in ordered if int(digest(x)[-1], 16) % 2 == parity][:limit]
    CACHE.parent.mkdir(parents=True, exist_ok=True)
    CACHE.write_text(json.dumps(corpus, ensure_ascii=False))
    return corpus


def correct(job):
    mode, lines = job
    payload = "".join(json.dumps(line) + "\n" for line in lines)
    process = subprocess.run([BINARY, "--pipe", mode], input=payload, capture_output=True, text=True, check=True)
    results = [json.loads(line) for line in process.stdout.splitlines()]
    if len(results) != len(lines):
        raise RuntimeError(f"expected {len(lines)} results, got {len(results)}")
    return results


def percent(part, whole):
    return round(100 * part / whole, 3) if whole else 0.0


def compare_words(gold, given, results):
    counts, failures = collections.Counter(), collections.Counter()
    for expected, source, result in zip(gold, given, results):
        actual = result["text"]
        counts["sentences"] += 1
        counts["exact"] += expected == actual
        words = [WORD.findall(x) for x in (expected, source, actual)]
        if len({len(x) for x in words}) != 1:
            counts["misaligned"] += 1
            continue
        for want, had, got in zip(*words):
            if want != had:
                counts["needed"] += 1
                outcome = "fixed" if got == want else "missed" if got == had else "wrong"
            else:
                counts["unchanged"] += 1
                outcome = "corrupted" if got != want else None
            if outcome:
                counts[outcome] += 1
            if outcome not in (None, "fixed"):
                failures[f"{outcome}: {want} -> {got}"] += 1
    return counts, failures


def contains_word(word, text):
    return re.search(rf"(?<!\w){re.escape(word)}(?!\w)", text) is not None


def evaluate(corpus):
    probes = json.loads(PROBES.read_text())
    foreign = [name for group in probes["foreign"].values() for name in group]
    if PROPER_NAMES.exists():
        foreign += PROPER_NAMES.read_text().split()
    foreign = [name for name in dict.fromkeys(foreign) if name not in NOT_FOREIGN]
    turkish = list(dict.fromkeys(name for group in probes["turkish"].values() for name in group))
    suffixes, numeric = probes["turkishSuffixes"], probes["numericSuffixes"]

    jobs = {
        "foreign": ("character", [t.format(name) for name in foreign for t in NAME_TEMPLATES]),
        "turkish": (
            "character",
            [t.format(name.translate(FOLD)) for name in turkish for t in TURKISH_NAME_TEMPLATES],
        ),
        "suffixes": ("character", [f"{x.translate(FOLD)} ile" for x in suffixes]),
        "numeric": ("character", [f"saat {x.translate(FOLD)} ile" for x in numeric]),
    }
    for split in ("dev", "test"):
        gold = corpus[f"tr-{split}"]
        jobs[f"folded-{split}"] = ("character", [x.translate(FOLD) for x in gold])
        jobs[f"clean-{split}"] = ("character", gold)
        jobs[f"english-{split}"] = ("character", corpus[f"en-{split}"])
        jobs[f"spelling-{split}"] = ("spelling", gold)
        jobs[f"combined-{split}"] = ("combined", gold)

    # Half the cores: quick without starving the rest of the machine.
    with concurrent.futures.ThreadPoolExecutor(max(1, (os.cpu_count() or 2) // 2)) as pool:
        done = dict(zip(jobs, pool.map(correct, jobs.values())))

    names, name_failures = {}, []

    def misses(job, items, templates, label):
        width, failed = len(templates), []
        for index, item in enumerate(items):
            texts = [r["text"] for r in done[job][index * width : (index + 1) * width]]
            if not all(contains_word(item, text) for text in texts):
                failed.append(item)
        name_failures.append((label, failed))
        return percent(len(failed), len(items))

    names["foreignNamesDamaged"] = misses("foreign", foreign, NAME_TEMPLATES, "foreign names damaged")
    names["turkishNamesMissed"] = misses("turkish", turkish, TURKISH_NAME_TEMPLATES, "Turkish names missed")
    names["turkishSuffixesMissed"] = misses("suffixes", suffixes, "x", "Turkish suffixes missed")
    names["numericSuffixesMissed"] = misses("numeric", numeric, "x", "numeric suffixes missed")

    scores, listings = {"names": names}, {}
    for split in ("dev", "test"):
        gold, english = corpus[f"tr-{split}"], corpus[f"en-{split}"]
        folded, folded_failures = compare_words(gold, jobs[f"folded-{split}"][1], done[f"folded-{split}"])
        clean, clean_failures = compare_words(gold, gold, done[f"clean-{split}"])
        foreign_text, english_failures = compare_words(english, english, done[f"english-{split}"])
        changed = {
            mode: [(a, b["text"]) for a, b in zip(gold, done[f"{mode}-{split}"]) if a != b["text"]]
            for mode in ("spelling", "combined")
        }
        suggestions = sum(r["suggestions"] for r in done[f"clean-{split}"])
        scores[split] = {
            "recall": percent(folded["fixed"], folded["needed"]),
            "precision": percent(folded["fixed"], folded["fixed"] + folded["wrong"] + folded["corrupted"]),
            "sentenceExact": percent(folded["exact"], folded["sentences"]),
            "turkishCorrupted": percent(clean["corrupted"], clean["unchanged"]),
            "englishCorrupted": percent(foreign_text["corrupted"], foreign_text["unchanged"]),
            "suggestionsPer100Words": percent(suggestions, sum(len(x.split()) for x in gold)),
            "spellingLinesChanged": percent(len(changed["spelling"]), len(gold)),
            "combinedLinesChanged": percent(len(changed["combined"]), len(gold)),
        }
        listings[split] = (folded_failures, clean_failures, english_failures, changed)
    return scores, listings["dev"], name_failures


def show(limit, listing, name_failures):
    folded, clean, english, changed = listing
    for title, failures in (("ASCII-folded", folded), ("already correct", clean), ("English", english)):
        print(f"\n[dev] {title}: most common failures")
        for text, count in failures.most_common(limit):
            print(f"  {count:4}  {text}")
    for mode, pairs in changed.items():
        print(f"\n[dev] correct text changed by {mode}")
        for before, after in pairs[:limit]:
            print(f"  - {before}\n  + {after}")
    for label, failed in name_failures:
        print(f"\n{label} ({len(failed)}): {' '.join(failed)}")


def main():
    parser = argparse.ArgumentParser(description="Local held-out evaluation for Titiz")
    parser.add_argument("--show", type=int, metavar="N", help="list the N most common dev failures")
    parser.add_argument("--update-baseline", action="store_true")
    parser.add_argument("--rebuild-corpus", action="store_true", help="re-read the strings from macOS")
    options = parser.parse_args()

    if not BINARY.exists():
        sys.exit("Build first: swift build -c release --product TitizEval")
    cached = CACHE.exists() and not options.rebuild_corpus
    corpus = json.loads(CACHE.read_text()) if cached else build_corpus()
    fingerprint = digest(json.dumps(corpus, sort_keys=True))[:16]

    scores, listing, name_failures = evaluate(corpus)
    baseline = json.loads(BASELINE.read_text()) if BASELINE.exists() else None
    if baseline and baseline["corpus"] != fingerprint:
        print("Baseline was recorded on a different corpus (macOS version); not comparing.\n")
        baseline = None

    regressed = False
    print(f"{'':32}{'now':>9}{'baseline':>10}")
    for group in ("test", "dev", "names"):
        for metric, value in scores[group].items():
            line = f"{group + ' ' + metric:32}{value:9.3f}"
            before = baseline["scores"][group].get(metric) if baseline else None
            if before is not None:
                line += f"{before:10.3f}"
                if value != before:
                    better = (value > before) == METRICS[metric]
                    regressed |= not better
                    line += "  better" if better else "  WORSE"
            print(line)

    if options.show:
        show(options.show, listing, name_failures)
    if options.update_baseline:
        BASELINE.write_text(json.dumps({"corpus": fingerprint, "scores": scores}, indent=2) + "\n")
        print(f"\nBaseline written to {BASELINE.relative_to(ROOT)}")
    elif regressed:
        sys.exit(2)


if __name__ == "__main__":
    main()
