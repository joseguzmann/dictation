#!/usr/bin/env python3
"""Cuánto material hay para ajustar Whisper a tu voz.

  ./estado.py            resumen
  ./estado.py --exportar dataset/   arma un dataset (audio + texto) con lo VERIFICADO

Lee ~/Library/Application Support/Dictado/corpus/: cada frase dictada (fuente "dictado") y
tu canal de las reuniones de Acta (fuente "acta"). "Verificado" = el texto que quedó en tu
app después de que lo viste (lo dejaste igual o lo corregiste): eso es la etiqueta buena.
Lo de Acta no está verificado: sirve para escuchar/corregir, no para entrenar a ciegas.
"""
import glob, json, os, shutil, sys
CORPUS = os.path.expanduser("~/Library/Application Support/Dictado/corpus")
META_HORAS = 5   # con menos de ~5 h verificadas, un ajuste fino casi no mueve la aguja

por = {}
filas = []
for j in glob.glob(os.path.join(CORPUS, "*", "*.json")):
    try:
        m = json.load(open(j))
    except Exception:
        continue
    f = m.get("fuente", "dictado")
    d = por.setdefault(f, {"n": 0, "seg": 0.0, "ver_n": 0, "ver_seg": 0.0})
    d["n"] += 1; d["seg"] += m.get("seg", 0)
    if m.get("verificado"):
        d["ver_n"] += 1; d["ver_seg"] += m.get("seg", 0)
        filas.append((j[:-5] + ".wav", m["verificado"]))

if not por:
    print("Todavía no hay corpus. Se llena solo al dictar (menú 🎙 › Guardar audio para entrenar).")
    sys.exit(0)
tot_ver = sum(d["ver_seg"] for d in por.values()) / 3600
for f, d in sorted(por.items()):
    print(f"{f:<8} {d['n']:>6} frases  {d['seg']/3600:6.2f} h   verificadas: {d['ver_n']:>5} ({d['ver_seg']/3600:.2f} h)")
print(f"\nverificado total: {tot_ver:.2f} h de {META_HORAS} h  ({min(100, 100*tot_ver/META_HORAS):.0f}%)")
if tot_ver < META_HORAS:
    print("Todavía no conviene entrenar: seguí dictando (ver README de esta carpeta).")

if "--exportar" in sys.argv:
    dst = sys.argv[sys.argv.index("--exportar") + 1]
    os.makedirs(os.path.join(dst, "audio"), exist_ok=True)
    with open(os.path.join(dst, "metadata.jsonl"), "w") as out:
        for wav, texto in filas:
            if os.path.exists(wav):
                nombre = os.path.basename(wav)
                shutil.copy(wav, os.path.join(dst, "audio", nombre))
                out.write(json.dumps({"file_name": "audio/" + nombre, "text": texto}, ensure_ascii=False) + "\n")
    print(f"exportado: {len(filas)} frases → {dst} (formato audiofolder de Hugging Face)")
