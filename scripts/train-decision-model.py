#!/usr/bin/env python3
"""Trains Sources/TitizCore/Resources/decision_model.json, which decides whether a correction is applied.

The engine reports the evidence behind its decisions (TitizEval --pipe-decisions); this script labels each
decision with the original text and fits a logistic regression. It only reads the "dev" halves used by
heldout-eval.py, so the "test" halves stay a fair check. Foreign names are split the same way.

The learned file holds weights only: no words and none of Apple's text.

  swift build -c release --product TitizEval
  python3 scripts/train-decision-model.py    # then build again and run heldout-eval.py
"""

import argparse
import collections
import concurrent.futures
import importlib.util
import json
import math
import os
import random
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REGRESSIONS = ROOT / "Datasets/regression_cases.json"
MODEL = ROOT / "Sources/TitizCore/Resources/decision_model.json"
spec = importlib.util.spec_from_file_location("heldout", ROOT / "scripts/heldout-eval.py")
heldout = importlib.util.module_from_spec(spec)
spec.loader.exec_module(heldout)

# Interface text is plentiful but unlike everyday prose: there `is` and `mac` are usually English words.
GROUP_WEIGHTS = {"everyday-folded": 8, "everyday-lowercase": 8, "name": 5}
FOLDS, EPOCHS, L2, RATE = 5, 30, 1e-4, 0.06
WORKERS = max(1, (os.cpu_count() or 2) // 2)


def partly_folded(text):
    """Half of the words typed without Turkish characters, as in a text that was corrected by hand."""
    rng = random.Random(text)
    return heldout.WORD.sub(lambda m: m.group().translate(heldout.FOLD) if rng.random() < 0.5 else m.group(), text)


def fixed_regressions():
    cases = json.loads(REGRESSIONS.read_text())
    return [c["expected"] for c in cases if c["mode"] == "character" and not c["knownFailure"]]


def training_texts():
    """(source, gold, group) triples; both texts have the same length."""
    corpus = json.loads(heldout.CACHE.read_text())
    everyday = heldout.everyday_corpus()["dev"]
    names = [name for name in heldout.foreign_names() if heldout.is_dev_name(name)]
    everyday += fixed_regressions()
    for gold in corpus["tr-dev"] + everyday:
        lower = heldout.lowercase(gold)
        prefix = "everyday-" if gold in everyday else ""
        yield gold.translate(heldout.FOLD), gold, prefix + "folded"
        yield lower.translate(heldout.FOLD), lower, prefix + "lowercase"
        yield gold, gold, "correct"
        if int(heldout.digest(gold)[1], 16) % 2:
            yield partly_folded(gold), gold, "mixed"
    for text in corpus["en-dev"]:
        yield text, text, "english"
    for name in names:
        for template in heldout.NAME_TEMPLATES:
            yield template.format(name), template.format(name), f"name {name}"
    for name in filter(heldout.is_dev_name, heldout.turkish_names()):
        for template in heldout.TURKISH_NAME_TEMPLATES:
            yield template.format(name.translate(heldout.FOLD)), template.format(name), f"name {name}"


def report(chunk):
    payload = "".join(json.dumps(source) + "\n" for source, _, _ in chunk)
    output = subprocess.run(
        [heldout.BINARY, "--pipe-decisions"], input=payload, capture_output=True, text=True, check=True
    ).stdout.splitlines()
    samples = []
    for (source, gold, group), line in zip(chunk, output, strict=True):
        fold = int(heldout.digest(gold.lower())[:8], 16) % FOLDS
        for item in json.loads(line):
            # Offsets are UTF-16; texts with characters outside the BMP are skipped.
            if len(source.encode("utf-16-le")) != 2 * len(source) or len(source) != len(gold):
                continue
            start = item["location"]
            want = gold[start : start + len(item["typed"])]
            # The words around a name are typed without Turkish characters, so only the name has a known answer.
            if group.startswith("name") and want != group[5:]:
                continue
            typed, best = (heldout.comparable(x) for x in (item["typed"], item["best"]))
            want = heldout.comparable(want)
            if typed == best:
                continue
            samples.append((item["evidence"], best == want, typed == want, group.split()[0], fold, f"{item['typed']}->{item['best']}"))
    return samples


def expand(x):
    return x + [x[i] * x[j] for i in range(len(x)) for j in range(i, len(x))]


def fit(job):
    samples, seed = job
    # Squared 0/1 evidence repeats the evidence itself; the L2 penalty shares the weight between both.
    merged = collections.Counter()
    for evidence, good, typed_right, group, _, _ in samples:
        # Damaging a correct word is worse than leaving a wrong one.
        merged[tuple(round(v, 2) for v in evidence), good] += (3 if typed_right else 1) * GROUP_WEIGHTS.get(group, 1)
    rows = [(expand(list(x)), float(good), min(n, 20) ** 0.75) for (x, good), n in merged.items()]
    size = len(rows[0][0])
    weights, bias, squares, bias_square = [0.0] * size, 0.0, [1e-3] * size, 1e-3
    rng = random.Random(seed)
    for epoch in range(EPOCHS):
        loss = 0.0
        rng.shuffle(rows)
        rate = RATE / (1 + epoch / 4)
        for x, y, n in rows:
            active = [(i, v) for i, v in enumerate(x) if v]
            z = bias + sum(weights[i] * v for i, v in active)
            error = n * (1 / (1 + math.exp(-max(-30.0, min(30.0, z)))) - y)
            loss -= n * math.log(max(1e-9, 1 - abs(error) / n))
            bias_square += error * error
            bias -= rate * error / math.sqrt(bias_square)
            for i, v in active:
                g = error * v + L2 * weights[i]
                squares[i] += g * g
                weights[i] -= rate * g / math.sqrt(squares[i])
    print(f"  fold {seed}: training loss {loss / sum(n for _, _, n in rows):.5f}")
    return weights, bias


def predict(model, evidence):
    weights, bias = model
    z = bias + sum(w * v for w, v in zip(weights, expand(evidence)))
    return 1 / (1 + math.exp(-max(-30.0, min(30.0, z))))


def main():
    parser = argparse.ArgumentParser(description="Train the decision model of Titiz")
    parser.add_argument("--threshold", type=float, default=0.7)
    parser.add_argument("--careful-threshold", type=float, default=0.88)
    parser.add_argument("--show", type=int, default=0, metavar="N", help="list the N most common damaged words")
    options = parser.parse_args()

    texts = list(training_texts())
    chunks = [texts[i :: WORKERS * 2] for i in range(WORKERS * 2)]
    with concurrent.futures.ThreadPoolExecutor(WORKERS) as pool:
        samples = [s for part in pool.map(report, chunks) for s in part]
    samples.sort(key=repr)
    print(f"{len(samples)} decisions, {collections.Counter(s[3] for s in samples)}")

    jobs = [([s for s in samples if s[4] != fold], fold) for fold in range(FOLDS)] + [(samples, 99)]
    with concurrent.futures.ProcessPoolExecutor(WORKERS) as pool:
        models = list(pool.map(fit, jobs))
    scored = [(predict(models[s[4]], s[0]), s) for s in samples]

    # Cross-validated: every decision is scored by a model that never saw its text.
    print(f"{'threshold':>9} {'fixed':>7} {'wrong':>6}  damaged by group")
    for threshold in (0.5, 0.6, 0.7, 0.8, 0.85, 0.9, 0.95):
        applied = [s for p, s in scored if p >= threshold]
        damaged = collections.Counter(s[3] for s in applied if s[2])
        wrong = sum(not s[1] and not s[2] for s in applied)
        print(f"{threshold:9} {sum(s[1] for s in applied):7} {wrong:6}  {dict(damaged)}")
    if options.show:
        damaged = collections.Counter((s[3], s[5]) for p, s in scored if p >= options.threshold and s[2])
        for (group, text), count in damaged.most_common(options.show):
            print(f"  {count:4}  {group}: {text}")

    weights, bias = models[-1]
    names = json.loads(MODEL.read_text())["features"]
    MODEL.write_text(
        json.dumps(
            {
                "features": names,
                "threshold": options.threshold,
                "carefulThreshold": options.careful_threshold,
                "bias": round(bias, 4),
                "linear": [round(w, 4) for w in weights[: len(names)]],
                "quadratic": [round(w, 4) for w in weights[len(names) :]],
            }
        )
        + "\n"
    )
    print(f"Wrote {MODEL.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
