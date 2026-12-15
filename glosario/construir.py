#!/usr/bin/env python3
"""Arma el glosario del dictado leyendo tus workspaces (fuentes.tsv).

Lee fuentes.tsv, recorre .md/.yaml/.tsv/.txt de cada carpeta y saca las palabras
"difíciles": nombres propios que no están en el diccionario (Supabase, Langfuse),
CamelCase (YouTrack, WhatsApp), siglas (AWS, TOEFL) y compuestos con guion
(flow-core, pre-commit).

Escribe, al lado de este script:
  glosario.json  términos por workspace, con puntaje (lo lee la app)
  comunes.txt    palabras comunes: la corrección difusa NUNCA las reemplaza

Todo local. glosario.json y comunes.txt están en .gitignore: juntan nombres de
clientes y de becas.
"""
import collections
import json
import math
import os
import re
import sys
import time
import unicodedata

AQUI = os.path.dirname(os.path.abspath(__file__))
RAIZ = os.path.dirname(AQUI)
EXTS = {".md", ".yaml", ".yml", ".tsv", ".txt"}
SALTAR_DIRS = {"node_modules", ".git", ".venv", "venv", "__pycache__", "build", "dist", ".next", "reuniones"}
# Las transcripciones traen justo los errores que queremos corregir ("Supabeis", "Lanfuse"):
# no pueden ser fuente del glosario.
SALTAR_ARCHIVO = re.compile(r"transcrip", re.I)
MAX_BYTES = 2_000_000

# Siglas y nombres que Whisper ya escribe bien solo: no gastan prompt.
OBVIAS = {
    "API", "URL", "HTTP", "HTTPS", "JSON", "SQL", "CLI", "README", "TODO", "PDF", "HTML", "CSS",
    "CEO", "CTO", "USD", "EUR", "OK", "UTC", "SSH", "VPS", "DNS", "PR", "PRS", "UI", "UX", "QA",
    "IA", "AI", "LLM", "LLMS", "RAG", "MCP", "JWT", "CRUD", "REST", "YAML", "CSV", "IDE", "SDK",
    "GitHub", "JavaScript", "TypeScript", "iPhone", "iOS", "macOS", "LinkedIn", "YouTube",
    "PowerPoint", "PostgreSQL", "OpenAI", "ChatGPT", "WhatsApp", "MacBook", "NOTA", "IMPORTANTE",
    "FEEDBACK", "STATE", "CLAUDE", "MEMORY", "NO", "SI", "SÍ", "NUNCA", "SIEMPRE", "TODO", "NADA",
    "AND", "THE", "FOR", "NOT", "BE", "FE", "DB", "ID", "IDS", "OT", "PF", "ETA", "FAQ", "GOALS",
    "TODAY", "MD", "PNG", "JPG", "SVG", "XML", "CVS", "PhD", "MSc", "MBA", "GPA",
}

RE_CODIGO = re.compile(r"```.*?```", re.S)
RE_URL = re.compile(r"https?://\S+|\S+@\S+")
RE_TOKEN = re.compile(r"[^\W\d_](?:[\w]|-(?=[^\W\d_]))*", re.U)


def leer_fuentes():
    fuentes = []
    with open(os.path.join(RAIZ, "fuentes.tsv"), encoding="utf-8") as f:
        for linea in f:
            if not linea.strip() or linea.startswith("#"):
                continue
            nombre, claves, carpetas = linea.rstrip("\n").split("\t")
            fuentes.append({
                "nombre": nombre,
                "claves": [c.strip().lower() for c in claves.split(",") if c.strip()],
                "carpetas": [os.path.expanduser(c.strip()) for c in carpetas.split(",") if c.strip()],
            })
    return fuentes


class SinPermiso(Exception):
    pass


def archivos(carpeta):
    def error(e):
        # macOS protege ~/Documents: sin permiso, os.walk falla en silencio y el glosario
        # saldría vacío para ese workspace. Mejor abortar sin tocar el glosario bueno.
        if isinstance(e, PermissionError) and e.filename == carpeta:
            raise SinPermiso(carpeta)
    for raiz, dirs, nombres in os.walk(carpeta, onerror=error):
        dirs[:] = [d for d in dirs if d not in SALTAR_DIRS and not d.startswith(".tmp")]
        for n in nombres:
            if os.path.splitext(n)[1].lower() in EXTS and not SALTAR_ARCHIVO.search(n):
                p = os.path.join(raiz, n)
                try:
                    if os.path.getsize(p) <= MAX_BYTES:
                        yield p
                except OSError:
                    pass


def sin_tildes(s):
    return "".join(c for c in unicodedata.normalize("NFD", s) if unicodedata.category(c) != "Mn")


def diccionario_ingles():
    try:
        with open("/usr/share/dict/words", encoding="utf-8") as f:
            return {w.strip().lower() for w in f}
    except OSError:
        return set()


def clase(tok):
    if len(tok) < 3 or "_" in tok or any(ch.isdigit() for ch in tok):
        return None
    if "-" in tok:
        partes = tok.split("-")
        if len(partes) <= 3 and all(len(p) >= 2 for p in partes) and tok == tok.lower():
            return "compuesto"
        return None
    if tok.isupper():
        return "sigla" if 3 <= len(tok) <= 10 else None
    if any(c.isupper() for c in tok[1:]):
        # CamelCase: al menos una mayúscula interna y alguna minúscula.
        # Los identificadores de código (originSessionId, CalendarSyncBackend)
        # no se dictan: fuera lowerCamel con prefijo largo y 3+ jorobas.
        if not any(c.islower() for c in tok):
            return None
        jorobas = len(re.findall(r"[A-Z][a-z]+", tok))
        prefijo = len(re.match(r"[a-z]*", tok).group(0))
        # lowerCamel sólo con prefijo de 1 letra (iPhone, iBT, eLearning)
        if prefijo > 1 or jorobas >= 3:
            return None
        return "camel"
    if tok[0].isupper():
        return "nombre"
    return None


def ortografia(palabras, *flags):
    import subprocess
    exe = os.path.join(AQUI, "ortografia")
    src = os.path.join(AQUI, "ortografia.swift")
    if not os.path.exists(exe) or os.path.getmtime(src) > os.path.getmtime(exe):
        subprocess.run(["swiftc", "-O", src, "-o", exe], check=True)
    r = subprocess.run([exe, *flags], input="\n".join(palabras), capture_output=True, text=True, check=True)
    return set(r.stdout.split())


def desconocidas(palabras):
    """Las que el corrector de macOS (es + en) NO conoce."""
    return ortografia(palabras)


def lista(nombre):
    p = os.path.join(AQUI, nombre)
    if not os.path.exists(p):
        return []
    with open(p, encoding="utf-8") as f:
        return [l.strip() for l in f if l.strip() and not l.startswith("#")]


def main():
    fuentes = leer_fuentes()
    ingles = diccionario_ingles()

    # conteos globales para decidir qué es palabra común
    minus = collections.Counter()        # apariciones en minúscula (palabra normal)
    total_cap = collections.Counter()    # apariciones con mayúscula
    por_ws = {}                          # ws -> {tok: [count, set(files)]}

    t0 = time.time()
    n_arch = 0
    for fu in fuentes:
        conteo = collections.defaultdict(lambda: [0, set()])
        for carpeta in fu["carpetas"]:
            if not os.path.isdir(carpeta):
                print(f"  (no existe: {carpeta})", file=sys.stderr)
                continue
            n_antes = n_arch
            for p in archivos(carpeta):
                try:
                    with open(p, encoding="utf-8", errors="ignore") as f:
                        texto = f.read()
                except OSError:
                    continue
                n_arch += 1
                texto = RE_URL.sub(" ", RE_CODIGO.sub(" ", texto))
                for tok in RE_TOKEN.findall(texto):
                    tok = tok.strip("-")
                    if tok.islower():
                        minus[tok] += 1
                    else:
                        total_cap[tok.lower()] += 1
                    c = clase(tok)
                    if c:
                        e = conteo[tok]
                        e[0] += 1
                        e[1].add(p)
            if n_arch == n_antes:
                raise SinPermiso(carpeta)
        por_ws[fu["nombre"]] = conteo

    def es_bueno(tok, c, n, df):
        if tok in OBVIAS or tok.upper() in OBVIAS:
            return False
        low = tok.lower()
        if c == "nombre":
            # palabra normal al inicio de oración: aparece mucho en minúscula
            if minus[low] > 0.25 * total_cap[low] or low in ingles:
                return False
            if minus[sin_tildes(low)] > 0.25 * total_cap[low]:
                return False
        if c == "sigla" and low in ingles and minus[low] > 0:
            return False
        # TERCERIZAR, EDITABLES: palabras gritadas, no siglas (también existen en minúscula)
        if c == "sigla" and len(tok) >= 6 and minus[low] >= 0.5 * total_cap[low]:
            return False
        if c in ("nombre", "sigla", "camel") and low not in raras:
            return False
        if c == "compuesto":
            # flow-core sí; "pre-commit"/"e-mail" casi siempre ya salen bien
            return n >= 4 and df >= 2
        return n >= 3 or df >= 2

    # filtro del corrector ortográfico (en minúscula: "Criterios", "PERO" son palabras normales)
    candidatos = {tok.lower() for c in por_ws.values() for tok, (n, fs) in c.items()
                  if clase(tok) in ("nombre", "sigla", "camel") and (n >= 3 or len(fs) >= 2)}
    raras = desconocidas(sorted(candidatos))

    excluir = {t.lower() for t in lista("excluir.txt")}
    extra = lista("extra.txt")

    salida = {"generado": time.strftime("%Y-%m-%d %H:%M"), "workspaces": []}
    global_score = collections.Counter()
    for fu in fuentes:
        terminos = []
        for tok, (n, files) in por_ws[fu["nombre"]].items():
            c = clase(tok)
            df = len(files)
            if tok.lower() in excluir or not es_bueno(tok, c, n, df):
                continue
            peso = {"camel": 1.5, "sigla": 1.2, "nombre": 1.0, "compuesto": 0.6}[c]
            score = round(peso * (1 + math.log(df)) * math.log(1 + n), 2)
            terminos.append({"t": tok, "clase": c, "n": n, "df": df, "score": score})
            global_score[tok] += score
        terminos.sort(key=lambda x: -x["score"])
        salida["workspaces"].append({
            "nombre": fu["nombre"], "claves": fu["claves"], "terminos": terminos[:400],
        })
    # extra.txt: siempre adentro, arriba de todo
    top = max(global_score.values(), default=1)
    for t in extra:
        global_score[t] = top * 2
    salida["global"] = [t for t, _ in global_score.most_common(600)]
    salida["workspaces"].append({"nombre": "extra", "claves": [],
                                 "terminos": [{"t": t, "clase": "extra", "n": 0, "df": 0, "score": 99} for t in extra]})

    with open(os.path.join(AQUI, "glosario.json"), "w", encoding="utf-8") as f:
        json.dump(salida, f, ensure_ascii=False, indent=1)

    terminos_set = {t.lower() for t in salida["global"]}
    # comunes = palabras REALES: el corpus en minúscula trae typos y rutas ("supabeis",
    # "mi-proyecto-work"), así que sólo cuentan las que el corrector conoce
    # (todas las formas: "OpenAI", "WhatsApp", "CoDaS"→"codas" también son palabras que existen)
    vistas = collections.Counter(minus)
    for w, k in total_cap.items():
        vistas[w] += k
    corpus = [w for w, k in vistas.items() if k >= 2 and len(w) >= 2 and "-" not in w]
    comunes = ortografia(corpus, "--conocidas") | ingles | {o.lower() for o in OBVIAS}
    # lo que escribís seguido en minúscula también es palabra suya ("tercerizar")
    comunes |= {w for w, k in minus.items() if k >= 8 and "-" not in w}
    comunes -= terminos_set
    with open(os.path.join(AQUI, "comunes.txt"), "w", encoding="utf-8") as f:
        f.write("\n".join(sorted(comunes)))

    print(f"{n_arch} archivos en {time.time() - t0:.1f}s · "
          f"{len(salida['global'])} términos globales · {len(comunes)} palabras comunes")
    for ws in salida["workspaces"]:
        print(f"  {ws['nombre']:<18} {len(ws['terminos']):>4}  " +
              ", ".join(t["t"] for t in ws["terminos"][:12]))


if __name__ == "__main__":
    try:
        main()
    except SinPermiso as e:
        print(f"ERROR: no pude leer {e} (¿permiso de Documentos?). El glosario anterior queda como estaba.")
        sys.exit(1)
