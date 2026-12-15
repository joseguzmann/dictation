#!/usr/bin/env python3
"""Falsos positivos: pasa ~1500 líneas REALES de tus workspaces por la corrección y lista
qué cambió. Cada cambio sobre texto que ya estaba bien es un error que la app metería.

  ./falsos.py [--bin ruta] [--limpiar]
"""
import collections, difflib, glob, os, random, re, subprocess, sys
AQUI = os.path.dirname(os.path.abspath(__file__))
BIN = os.path.join(AQUI, "..", "build", "Dictado.app", "Contents", "MacOS", "Dictado")
if "--bin" in sys.argv: BIN = sys.argv[sys.argv.index("--bin") + 1]
EXTRA = ["--limpiar"] if "--limpiar" in sys.argv else []   # también la limpieza
random.seed(7)
fs = []
# las carpetas de fuentes.tsv: tu propio texto, ya bien escrito
for l in open(os.path.join(AQUI, "..", "fuentes.tsv"), encoding="utf-8"):
    if l.startswith("#") or l.count("\t") < 2: continue
    for c in l.rstrip("\n").split("\t")[2].split(","):
        fs += glob.glob(os.path.join(os.path.expanduser(c.strip()), "**", "*.md"), recursive=True)
lineas = []
for f in random.sample(fs, min(200, len(fs))):
    try:
        ls = [l.strip() for l in open(f, errors="ignore") if len(l.split()) > 6 and not l.startswith(("|", "```", "#"))]
    except OSError:
        continue
    lineas += random.sample(ls, min(8, len(ls)))
lineas = [re.sub(r"[`*_\[\]()|>#]", " ", l) for l in lineas][:1500]
cambios = []
for i in range(0, len(lineas), 50):
    trozo = lineas[i:i + 50]
    out = subprocess.run([BIN, "--corregir", "\n".join(trozo)] + EXTRA, capture_output=True, text=True).stdout.rstrip("\n").split("\n")
    for a, b in zip(trozo, out):
        if EXTRA:   # la limpieza saca espacios antes de signos y los "…": eso es lo esperado
            norm = lambda x: re.sub(r"\s+(?=[,.;:?!])|\.\.\.|…", "", x)
            a, b = norm(a), norm(b)
        aw, bw = a.split(), b.split()
        for op in difflib.SequenceMatcher(None, aw, bw).get_opcodes():
            if op[0] != "equal":
                cambios.append((" ".join(aw[op[1]:op[2]]), " ".join(bw[op[3]:op[4]])))
print(f"{len(lineas)} líneas, {len(cambios)} cambios")
for (a, b), n in collections.Counter(cambios).most_common(40):
    print(f"{n:3}  {a!r} -> {b!r}")
