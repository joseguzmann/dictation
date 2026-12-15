#!/bin/sh
# Compila build/Dictado.app y la firma con el certificado Apple Development.
# Firmada con un certificado estable, macOS recuerda los permisos (micrófono,
# accesibilidad) entre compilaciones; con firma ad-hoc habría que darlos cada vez.
set -e
cd "$(dirname "$0")"
DIR="$(pwd)"
# la primera vez: tus listas salen de los ejemplos (las reales no van a git)
for f in fuentes.tsv correcciones.tsv glosario/extra.txt glosario/excluir.txt eval/frases.tsv; do
  [ -f "$f" ] || cp "${f%.*}.ejemplo.${f##*.}" "$f"
done
APP=build/Dictado.app
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -target arm64-apple-macosx14.0 Sources/*.swift -o "$APP/Contents/MacOS/Dictado"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.dynecron.dictado</string>
  <key>CFBundleName</key><string>Dictado</string>
  <key>CFBundleExecutable</key><string>Dictado</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Dictado transcribe tu voz localmente con Whisper.</string>
  <key>DictadoDir</key><string>$DIR</string>
</dict></plist>
EOF
ID=$(security find-identity -p codesigning -v | awk -F'"' '/Apple Development/{print $2; exit}')
if [ -n "$ID" ]; then codesign --force --sign "$ID" "$APP"; else codesign --force --sign - "$APP"; fi
echo "listo: $DIR/$APP  (firmada con: ${ID:-ad-hoc})"
