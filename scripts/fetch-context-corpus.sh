#!/usr/bin/env bash
# Downloads the public Turkish texts that context_model.bin is trained on (about 1.8 GB):
# parts 0-15 of Turkish mC4 (AllenAI, ODC-BY) and the Turkish sentences of Tatoeba (CC BY 2.0 FR).
#
#   scripts/fetch-context-corpus.sh <new directory>
set -euo pipefail

target="${1:?Usage: scripts/fetch-context-corpus.sh <directory>}"
mkdir -p "$target"
for part in $(seq -f '%05g' 0 15); do
  name="c4-tr.tfrecord-${part}-of-01024.json.gz"
  curl -fL --retry 3 --continue-at - -o "$target/$name" \
    "https://huggingface.co/datasets/allenai/c4/resolve/main/multilingual/$name"
  gzip -t "$target/$name"
done
curl -fL --retry 3 --continue-at - -o "$target/tur_sentences.tsv.bz2" \
  "https://downloads.tatoeba.org/exports/per_language/tur/tur_sentences.tsv.bz2"
