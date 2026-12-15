#!/usr/bin/env python3
"""Mide cuántos términos salen bien, con el MISMO binario que dicta.

  ./evaluar.py                 # audios de audio/ (voz sintética, ver generar.sh)
  ./evaluar.py --mios          # tus grabaciones de mios/ (ver README)
  ./evaluar.py --bin ruta      # otro binario (por defecto, el de la app)

Compara: sin glosario · glosario en el prompt · glosario + corrección.
"""
import os, subprocess, sys, unicodedata
AQUI = os.path.dirname(os.path.abspath(__file__))
BIN = os.path.join(AQUI, "..", "build", "Dictado.app", "Contents", "MacOS", "Dictado")
args = sys.argv[1:]
if "--bin" in args: BIN = args[args.index("--bin") + 1]
carpeta = "mios" if "--mios" in args else "audio"

def plano(s):
    s = unicodedata.normalize("NFD", s.lower())
    return "".join(c for c in s if unicodedata.category(c) != "Mn")

filas = [l.rstrip("\n").split("\t") for l in open(os.path.join(AQUI, "frases.tsv"), encoding="utf-8")
         if l.strip() and not l.startswith("#")]
# un solo servidor para toda la corrida (cada llamada al binario lo reusa)
servidor = None
if subprocess.run(["curl", "-s", "-o", "/dev/null", "127.0.0.1:8177/"]).returncode != 0:
    servidor = subprocess.Popen(["/opt/homebrew/bin/whisper-server", "-m",
                                 os.path.expanduser("~/Library/Caches/whisper.cpp/ggml-large-v3-turbo.bin"),
                                 "--host", "127.0.0.1", "--port", "8177", "-l", "es", "-nt", "-sns", "-t", "6", "-ac", "1024"],
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    import time
    while subprocess.run(["curl", "-s", "-o", "/dev/null", "127.0.0.1:8177/"]).returncode != 0:
        time.sleep(0.2)
configs = [("sin glosario", ["--sin-glosario", "--sin-correccion"]),
           ("prompt", ["--sin-correccion"]),
           ("prompt+corrección", [])]
res = {c: [0, 0] for c, _ in configs}
for id_, voz, ctx, frase, terms in filas:
    wav = os.path.join(AQUI, carpeta, f"{id_}.wav")
    if not os.path.exists(wav):
        continue
    print(f"\n{id_} [{ctx}] {frase}")
    for nombre, extra in configs:
        a = [BIN, "--archivo", wav] + extra + (["--contexto", ctx] if ctx != "-" else [])
        t = subprocess.run(a, capture_output=True, text=True).stdout.strip()
        ts = terms.split(",")
        ok = [x for x in ts if plano(x) in plano(t)]
        res[nombre][0] += len(ok); res[nombre][1] += len(ts)
        print(f"   {nombre:<18} {len(ok)}/{len(ts)}  {t}")
print()
for nombre, (h, n) in res.items():
    print(f"{nombre:<18} {h}/{n} términos  ({100 * h // max(n, 1)}%)")
if servidor:
    servidor.terminate()
