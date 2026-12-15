#!/bin/sh
# Genera audio/<id>.wav con la voz sintética del Mac (16 kHz mono) desde frases.tsv.
cd "$(dirname "$0")" && mkdir -p audio
grep -v '^#' frases.tsv | while IFS="$(printf '\t')" read id voz ctx frase terms; do
  say -v "$voz" -o "audio/$id.wav" --data-format=LEI16@16000 "$frase"
done
