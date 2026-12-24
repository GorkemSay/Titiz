# Titiz Evaluation Datasets

This directory stores development fixtures and schema definitions for `TitizEval`.

## Files

- `dev_cases.json` — Checked-in development and regression suite covering all three operating modes (`character`, `spelling`, `combined`), clean sentences, code-switched English+Turkish, colliding entities, minimal pairs, and fused clitics.
- `regression_cases.json` — Hand-written cases for the v1.2.1 fixes, run by `swift test`. `knownFailure: true` marks a bug that is not fixed yet; the test fails when such a case starts passing, so its flag must be flipped together with the fix.
- `name_probes.json` — Hand-written foreign names (must stay untouched) and Turkish names and suffixes (must be restored) used by `scripts/heldout-eval.py`.
- `everyday_texts.json` — 210 hand-written, correct everyday texts (messages, emails, recipes, news style, names), used by `scripts/heldout-eval.py`.
- `heldout_baseline.json` — Recorded aggregate scores of `scripts/heldout-eval.py`. Contains no corpus text.
- `blind_cases.schema.json` — JSON Schema (Draft 2020-12) defining the exact format for held-out blind evaluation files.
- `blind_cases.json` *(gitignored, local-only)* — Optional user-supplied held-out blind dataset. Never commit blind datasets to git and never inspect individual blind examples when tuning thresholds or rules.

## Blind Evaluation Workflow

1. Create a local `Datasets/blind_cases.json` file conforming to `Datasets/blind_cases.schema.json`.
   - Ensure `expected` strings are UTF-8 NFC normalized.
   - For clean sentences (`isCleanSentence: true`), set `expected == input` and `expectedEdits: []`.
   - Ensure each entry in `expectedEdits` corresponds 1-to-1 to a minimal token diff between `input` and `expected`.
2. Run summary-only blind evaluation alongside the dev suite (or standalone):

```bash
# Run both dev and blind summary-only reports
swift run TitizEval --blind Datasets/blind_cases.json

# Run blind evaluation alone (per-case text payloads are strictly suppressed)
swift run TitizEval --blind Datasets/blind_cases.json --blind-only

# Enforce all Phase 2 quality and latency exit gates (exits with status 2 if any fail)
swift run TitizEval --blind Datasets/blind_cases.json --enforce-gates
```

When `--blind` is used, `TitizEval` automatically suppresses per-case `input` / `expected` / `actual` output in both text and JSON modes so developers and coding agents observe only aggregate quality and latency metrics.

## Held-Out Evaluation on macOS Strings

`dev_cases.json` is small and fully solved, so it cannot show whether a change helps or hurts on ordinary text. `scripts/heldout-eval.py` strips the Turkish characters from about 20,000 Turkish UI strings installed with macOS, corrects them and compares the result with the originals. It also checks correct Turkish, English text and names.

```bash
swift build -c release --product TitizEval
python3 scripts/heldout-eval.py                    # compare with the baseline (exits with 2 if any score is worse)
python3 scripts/heldout-eval.py --show 30          # also list the most common failures
python3 scripts/heldout-eval.py --update-baseline  # record new scores
```

- The strings belong to Apple. They are cached in `scripts/.cache/` (gitignored) and must never be committed.
- The corpus is split into two halves. Failures are listed only for the `dev` half; quote the `test` half.
- `spellingLinesChanged` and `combinedLinesChanged` count every change to correct text, including legitimate ones such as capitalising a sentence fragment. Read them as a trend, not an error rate.
- `everyday-dev` and `everyday-test` score `everyday_texts.json` as written and in lowercase. Each half has only about 355 words with Turkish characters, so one word moves recall by about 0.3 points. The texts were written for this test, not collected from users.
- **Fair scoring:** both spellings count as correct for `öğe`/`öge` and `silüet`/`siluet` (`SPELLING_VARIANTS`). Circumflexes are removed from the input, as on an English keyboard, and ignored when comparing (`kâğıt` = `kağıt`). This affects scoring only, never the engine. Do not add a pair just because the engine gets it wrong.
- `unseenForeignNamesDamaged` and `unseenTurkishNamesMissed` count only names that did not train the decision model.
- Short pieces such as `ın` and `ı` are suffixes after an apostrophe (`Notlar’ın`) and count as real errors.
- The baseline is only compared with the texts it was recorded on. Record a new one after a macOS update or a change to `everyday_texts.json`.

## Held-Out Evaluation on Web Passages

`scripts/web-eval.py` does the same with 5,000 passages (about 570,000 words) of Turkish web text, which is full of names and foreign words. The passages come from part 16 of Turkish mC4 (about 107 MB, ODC-BY); the shipped models are trained on parts 0-15.

```bash
name=c4-tr.tfrecord-00016-of-01024.json.gz
curl -fL -o "<directory>/$name" "https://huggingface.co/datasets/allenai/c4/resolve/main/multilingual/$name"
python3 scripts/build-web-eval.py "<directory>/$name"   # writes scripts/.cache/heldout_web.json
python3 scripts/web-eval.py dev --show 20               # list the most common failures
python3 scripts/web-eval.py test                        # quote these totals
```

- The passages belong to their authors: the cache is gitignored and must never be committed.
- Web text has typing errors and glued words. Passages with obvious misspellings are left out, but some errors remain, so compare versions (`--binary`) rather than reading the figures as absolute.

## Training the Letter Model

`Sources/TitizCore/Resources/letter_model.bin` judges from its letters how an unknown word or name is probably spelled (`Kibritoglu` -> `Kibritoğlu`). It uses the texts of the context model; the commands are at the top of `scripts/train-letter-model.cpp`. Train the decision model again afterwards.

## Training the Decision Model

`Sources/TitizCore/Resources/decision_model.json` weighs frequency, context, dictionary and language evidence to decide whether a correction is applied. It holds only weights: no words and no corpus text.

```bash
swift build -c release --product TitizEval
python3 scripts/train-decision-model.py            # labels the engine's own decisions, prints cross-validated results
swift build -c release --product TitizEval && python3 scripts/heldout-eval.py
```

- It trains on the `dev` halves, web passages included (see above; required), half of the names, and the fixed `regression_cases.json`. Those cases are therefore no independent proof; quote the `test` halves.
- Choose settings with the printed cross-validation, never with the `test` scores.
- Changing the evidence in `DecisionModel.swift` requires training again; the app refuses a model that does not match.
