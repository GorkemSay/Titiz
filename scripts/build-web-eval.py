#!/usr/bin/env python3
"""Collects passages of real Turkish web text with names and mixed languages for heldout-eval.py.

Reads one part of Turkish mC4 that train-context-model.cpp never sees (part 16) and writes
scripts/.cache/heldout_web.json. The texts belong to their authors: the cache is gitignored and must never be
committed.

  python3 scripts/build-web-eval.py <directory>/c4-tr.tfrecord-00016-of-01024.json.gz
"""

import gzip
import hashlib
import importlib.util
import json
import itertools
import re
import struct
import sys
import unicodedata
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("corpus", ROOT / "scripts/prepare-context-corpus.py")
corpus = importlib.util.module_from_spec(spec)
spec.loader.exec_module(corpus)

CACHE = ROOT / "scripts/.cache/heldout_web.json"
LIMIT = 2_500  # passages per split
LENGTH = 800  # characters after which a passage ends with its line
NOT_PROSE = re.compile(r"https?:|www\.|[@#{}<>|\\]")


table = (ROOT / "Sources/TitizCore/Resources/tr_freq.bin").read_bytes()
FREQUENCIES = {
    struct.unpack_from("<Q", table, 16 + 9 * i)[0]: table[24 + 9 * i] / 255 * 7 - 8
    for i in range(struct.unpack_from("<I", table, 8)[0])
}
LOWER = str.maketrans("IİÇĞÖŞÜ", "ıiçğöşü")
FOLD = str.maketrans("çğıöşü", "cgiosu")
SPELLINGS = {"c": "cç", "g": "gğ", "i": "iı", "o": "oö", "s": "sş", "u": "uü"}
known = {}


def frequency(word):
    value = 14695981039346656037
    for byte in word.encode():
        value = (value ^ byte) * 1099511628211 % 2**64
    return FREQUENCIES.get(value, -8.2)


def is_misspelled(word):
    """Whether another spelling with the same ASCII letters is a thousand times as common (`kirmizi`, `Için`).

    Capitalized words in plain ASCII do not count, because they may be foreign names.
    """
    if word not in known:
        lower = word.translate(LOWER).lower()
        folded = lower.translate(FOLD)
        known[word] = False
        if (word[0].islower() or lower.replace("ı", "i") != folded) and sum(c in SPELLINGS for c in folded) <= 9:
            best = max(map(frequency, map("".join, itertools.product(*(SPELLINGS.get(c, c) for c in folded)))))
            known[word] = best - frequency(lower) >= 3
    return known[word]


def passage(text):
    """The first run of ordinary lines; foreign lines between Turkish ones stay in."""
    lines, size = [], 0
    for line in text.split("\n"):
        line = unicodedata.normalize("NFC", line).translate(corpus.PUNCTUATION).strip()
        if len(line) > 2 * LENGTH or NOT_PROSE.search(line):
            if size > LENGTH / 4:
                break
            lines, size = [], 0
            continue
        if line:
            lines.append(line)
            size += len(line)
        if size > LENGTH:
            break
    result = "\n".join(lines)
    return result if size > LENGTH / 4 and corpus.share_of_special_letters(result) >= 0.08 else None


def main():
    splits = {"dev": {}, "test": {}}
    with gzip.open(sys.argv[1], "rt", encoding="utf-8") as pages:
        for page in pages:
            text = json.loads(page)["text"]
            if corpus.share_of_special_letters(text) < 0.08 or corpus.TYPED_WITHOUT.search(text):
                continue
            text = passage(text)
            if text and not any(map(is_misspelled, corpus.WORD.findall(text))):
                digest = hashlib.sha256(text.encode()).hexdigest()
                splits["dev" if int(digest[-1], 16) % 2 == 0 else "test"][digest] = text
            if min(map(len, splits.values())) >= 4 * LIMIT:
                break
    result = {name: [texts[key] for key in sorted(texts)[:LIMIT]] for name, texts in splits.items()}
    CACHE.parent.mkdir(parents=True, exist_ok=True)
    CACHE.write_text(json.dumps(result, ensure_ascii=False))
    print({name: (len(texts), sum(len(x.split()) for x in texts)) for name, texts in result.items()})


if __name__ == "__main__":
    main()
