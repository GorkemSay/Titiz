#!/usr/bin/env python3
"""Extracts clean Turkish lines from the downloaded corpora for train-context-model.cpp.

  python3 -I scripts/prepare-context-corpus.py <download directory> <output directory>
"""

import bz2
import concurrent.futures
import gzip
import json
import re
import sys
import unicodedata
from pathlib import Path

WORD = re.compile(r"[^\W\d_]+")
SPECIAL = re.compile(r"[çğıöşüÇĞİÖŞÜ]")
# Words that only occur in Turkish typed without Turkish characters.
TYPED_WITHOUT = re.compile(r"\b(cok|icin|degil|cunku|guzel|turkiye|tesekkurler|disari|hersey|birsey|yarin|ogrenci)\b", re.I)
PUNCTUATION = str.maketrans({"“": '"', "”": '"', "„": '"', "«": '"', "»": '"', "’": "'", "‘": "'", "…": ".", "\t": " "})


def share_of_special_letters(text):
    letters = sum(map(len, WORD.findall(text)))
    return len(SPECIAL.findall(text)) / letters if letters else 0


def lines_of_web_page(text):
    """About every sixth letter of Turkish is special; other languages and careless typing stay far below."""
    if share_of_special_letters(text) < 0.08 or TYPED_WITHOUT.search(text):
        return
    for line in text.split("\n"):
        words = len(WORD.findall(line))
        if words >= 4 and (words < 8 or share_of_special_letters(line) >= 0.04):
            yield line


def convert(job):
    source, target = job
    seen, kept = set(), 0
    with open(target, "w", encoding="utf-8") as output:
        if source.name.endswith(".json.gz"):
            with gzip.open(source, "rt", encoding="utf-8") as stream:
                lines = (line for page in stream for line in lines_of_web_page(json.loads(page)["text"]))
                kept = write(lines, seen, output)
        else:
            with bz2.open(source, "rt", encoding="utf-8") as stream:
                lines = (row.rstrip("\n").split("\t")[2] for row in stream)
                kept = write((x for x in lines if not TYPED_WITHOUT.search(x)), seen, output)
    return source.name, kept


def write(lines, seen, output):
    kept = 0
    for line in lines:
        line = unicodedata.normalize("NFC", line).translate(PUNCTUATION).strip()
        key = hash(line)
        if key in seen:
            continue
        seen.add(key)
        output.write(line + "\n")
        kept += 1
    return kept


def main():
    source, target = Path(sys.argv[1]), Path(sys.argv[2])
    target.mkdir(parents=True, exist_ok=True)
    jobs = [(p, target / (p.name.split(".json")[0].split(".tsv")[0] + ".txt")) for p in sorted(source.glob("*.*z*"))]
    with concurrent.futures.ProcessPoolExecutor(6) as pool:
        for name, kept in pool.map(convert, jobs):
            print(f"{name}: {kept:,} lines")


if __name__ == "__main__":
    main()
