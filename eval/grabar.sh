#!/bin/bash
# Graba TU voz leyendo cada frase de frases.tsv → eval/mios/<id>.wav (16 kHz mono).
# Después: ./evaluar.py --mios     (la voz sintética no es tu acento: esto es lo que vale)
# Agregá frases tuyas a frases.tsv cuando quieras; las grabaciones quedan fuera de git.
cd "$(dirname "$0")" && mkdir -p mios
MIC="${MIC:-:0}"     # ffmpeg -f avfoundation -list_devices true -i ""  para ver otros
grep -v '^#' frases.tsv | while IFS=$'\t' read -r id voz ctx frase terms; do
  [ -f "mios/$id.wav" ] && [ -z "$REGRABAR" ] && continue
  printf '\n\033[1m%s\033[0m  %s\n  Enter para grabar, Enter para terminar…' "$id" "$frase"
  read -r < /dev/tty
  ffmpeg -loglevel error -f avfoundation -i "$MIC" -ac 1 -ar 16000 -y "mios/$id.wav" < /dev/null &
  pid=$!
  read -r < /dev/tty
  kill -INT $pid; wait $pid 2>/dev/null
  echo "  ✓ mios/$id.wav"
done
