#!/usr/bin/env bash
set -euo pipefail

OUTPUT_DIR="/tmp/titiz-v120-corpora"

usage() {
  cat <<'EOF'
Usage: scripts/fetch-corpora.sh [options]

Downloads the verified CC BY 4.0 (Leipzig Corpora Collection) and CC BY 2.0 FR (Tatoeba)
Turkish corpora used to build Titiz's v1.2.0 `tr_freq.bin` frequency table.

Options:
  --output-dir <dir>   Target download directory (default: /tmp/titiz-v120-corpora)
  -h, --help           Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --output-dir)
      OUTPUT_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

mkdir -p "${OUTPUT_DIR}"

CORPORA=(
  "tur_wikipedia_2021_1M.tar.gz|https://downloads.wortschatz-leipzig.de/corpora/tur_wikipedia_2021_1M.tar.gz"
  "tur_news_2020_1M.tar.gz|https://downloads.wortschatz-leipzig.de/corpora/tur_news_2020_1M.tar.gz"
  "tur_news_2022_1M.tar.gz|https://downloads.wortschatz-leipzig.de/corpora/tur_news_2022_1M.tar.gz"
  "tur_news_2023_1M.tar.gz|https://downloads.wortschatz-leipzig.de/corpora/tur_news_2023_1M.tar.gz"
  "tur_news_2024_1M.tar.gz|https://downloads.wortschatz-leipzig.de/corpora/tur_news_2024_1M.tar.gz"
  "tur_mixed_2014_1M.tar.gz|https://downloads.wortschatz-leipzig.de/corpora/tur_mixed_2014_1M.tar.gz"
  "tur_sentences.tsv.bz2|https://downloads.tatoeba.org/exports/per_language/tur/tur_sentences.tsv.bz2"
)

echo "==> Downloading ${#CORPORA[@]} verified Turkish corpora into ${OUTPUT_DIR}..."
for entry in "${CORPORA[@]}"; do
  filename="${entry%%|*}"
  url="${entry#*|}"
  dest="${OUTPUT_DIR}/${filename}"

  if [[ -s "${dest}" ]]; then
    echo "  [skip] ${filename} already exists ($(du -h "${dest}" | awk '{print $1}'))"
    continue
  fi

  echo "  [fetch] ${filename} <- ${url}"
  curl -fL --retry 3 --continue-at - -o "${dest}" "${url}"
done

echo "==> Download complete. File sizes and SHA-256 checksums:"
ls -lh "${OUTPUT_DIR}"
shasum -a 256 "${OUTPUT_DIR}"/*
