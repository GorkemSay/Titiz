#!/usr/bin/env python3
"""Measures Karakter on unseen web passages, by kind of word (texts: build-web-eval.py).

    swift build -c release --product TitizEval && python3 scripts/web-eval.py dev --show 20

`folded` is the text typed without Turkish characters, `clean` the correct text that must stay as it is. Only the
dev half lists words; look at nothing but the totals of the test half.
"""

import argparse
import collections
import concurrent.futures
import importlib.util
import json
import os
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("heldout", ROOT / "scripts/heldout-eval.py")
heldout = importlib.util.module_from_spec(spec)
spec.loader.exec_module(heldout)

KINDS = ("lowercase", "name", "sentence start", "capitals")


def corrected(texts):
    chunks = [("character", texts[i : i + 100]) for i in range(0, len(texts), 100)]
    with concurrent.futures.ThreadPoolExecutor(max(1, (os.cpu_count() or 2) // 2)) as pool:
        return [result["text"] for part in pool.map(heldout.correct, chunks) for result in part]


def kind(text, match):
    word, before = match.group(), text[: match.start()].rstrip(" \"('")
    if word.isupper() and len(word) > 1:
        return "capitals"
    if not word[0].isupper():
        return "lowercase"
    starts = not before or before[-1] in ".!?:;\n-•*" or "\n" in text[len(before) : match.start()]
    return "sentence start" if starts else "name"


def main():
    parser = argparse.ArgumentParser(description="Score Karakter on web passages")
    parser.add_argument("split", choices=("dev", "test"))
    parser.add_argument("--binary", type=Path, help="TitizEval of another version, to compare")
    parser.add_argument("--show", type=int, default=0, metavar="N", help="list the N most common dev failures")
    options = parser.parse_args()
    if options.binary:
        heldout.BINARY = options.binary

    gold_texts = json.loads(heldout.WEB.read_text())[options.split]
    for label, inputs in (("folded", [t.translate(heldout.FOLD) for t in gold_texts]), ("clean", gold_texts)):
        counts, failures, misaligned = collections.Counter(), collections.defaultdict(collections.Counter), 0
        for texts in zip(gold_texts, inputs, corrected(inputs)):
            texts = [heldout.comparable(t) for t in texts]
            words = [list(heldout.WORD.finditer(t)) for t in texts]
            if len({len(w) for w in words}) > 1:
                misaligned += 1
                continue
            for matches in zip(*words):
                gold, typed, output = (m.group() for m in matches)
                group = kind(texts[0], matches[0])
                outcome = "changeable" if gold != typed else "correct"
                counts[group, outcome] += 1
                if output != gold:
                    counts[group, outcome, "wrong"] += 1
                    failures[group, outcome][f"{gold} -> {output}"] += 1
        for group in KINDS:
            changeable, wrong = counts[group, "changeable"], counts[group, "changeable", "wrong"]
            correct, damaged = counts[group, "correct"], counts[group, "correct", "wrong"]
            restored = f"restored {100 * (1 - wrong / changeable):6.2f}% of {changeable:6}" if changeable else " " * 27
            print(f"{label:6} {group:14} {restored}  damaged {damaged:4} of {correct:6} ({100 * damaged / max(1, correct):.3f}%)")
        if misaligned:
            print(f"{label:6} {misaligned} passages not counted: their words were split differently")
        if options.show and options.split == "dev":
            for (group, outcome), words in failures.items():
                print(f"  {group}, {outcome}: " + ", ".join(f"{w} ({n})" for w, n in words.most_common(options.show)))


if __name__ == "__main__":
    main()
