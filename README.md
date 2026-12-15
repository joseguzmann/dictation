# dictado

Dictado para cualquier app del Mac que **conoce tu vocabulario** (nombres de tus
proyectos, YouTrack, Supabase, LangGraph…) y entiende cuando mezclás **español e inglés** en la misma frase.
Todo local: Whisper large-v3-turbo vía `whisper-server` en `127.0.0.1`. Nada sale de la máquina.

## Tus listas (no van a git)

`fuentes.tsv` (qué carpetas leer), `correcciones.tsv`, `glosario/extra.txt`,
`glosario/excluir.txt` y `eval/frases.tsv` nombran tus clientes y proyectos: están en
`.gitignore`. `build.sh` los crea la primera vez desde los `*.ejemplo.*`.

## Uso

```sh
./build.sh                 # compila y firma build/Dictado.app
open build/Dictado.app     # aparece un 🎙 en la barra de menú
```

| gesto | qué hace |
|---|---|
| **mantener ⌥ derecho** | dictás mientras la tenés apretada; al soltar termina |
| **doble toque de ⌥ derecho** | manos libres: dictás hasta el próximo toque (o 20 s sin hablar). Un toque suelto no hace nada |
| **Esc** (manos libres) | cancela |
| **Enter** (dictando) | termina, espera a que se escriba la última frase y recién ahí manda el Enter (⇧Enter pasa normal) |
| ⌥ derecho + otra tecla | no dicta (estabas escribiendo un símbolo) |
| **⇧ + ⌥ derecho** | aprende de lo que tengas **seleccionado** (ver "Cómo aprende") |

El texto **aparece directo en la app que tenga el foco mientras hablás**: cada ~0,7 s se
escribe un borrador de la frase en curso, y en cada pausa (~0,6 s) se reemplaza por la versión
final (sólo se borra y reescribe la parte que cambió). La única señal en pantalla es un punto
chico abajo al centro: rojo que late con tu voz, con aro en manos libres, gris mientras
termina de escribir. Cancelar (Esc) borra el borrador que había quedado.

**Velocidad:** Whisper corre con una ventana de audio de 20 s (`-ac 1024`) en vez de 30: cada
frase tarda ~360 ms en vez de ~540–900 ms, con el mismo resultado en `eval/`. Por eso ninguna
frase pasa de 19 s; un audio más largo se transcribe por tramos.

**Primera vez:** macOS pide *Micrófono* y *Accesibilidad* (Ajustes › Privacidad y seguridad ›
Accesibilidad › Dictado). Accesibilidad hace falta para la tecla global y para escribir en otras
apps. La app está firmada con tu certificado Apple Development, así que los permisos **no se
pierden al recompilar**.

## Por qué entiende mejor que el dictado del IDE

Dos palancas, medidas con `eval/`:

1. **El glosario va en el prompt de Whisper.** Whisper tiende a escribir las palabras que vio en
   el prompt. Entran ~60 términos (con 25 rinde menos y con 120 se trunca), y lo del
   workspace activo va al final, que es lo que Whisper conserva.
2. **Corrección por sonido.** Lo que igual sale mal se compara contra el glosario con una clave
   fonética pensada para nombres en inglés dichos por un hispanohablante (v=b=w, c=k=q,
   z=s, h muda): `Supaba se → Supabase`, `U-Track → YouTrack`, `su pavase → Supabase`,
   `del anfuse → de Langfuse`. Es determinista, no hay un LLM reescribiendo la frase.

**Contexto:** el título de la ventana activa elige el workspace. Si estás en VS Code con
`mi-proyecto-work`, el vocabulario de ese proyecto va primero. Las claves están en `fuentes.tsv`.

### Medido

Las frases de `eval/frases.tsv`, dichas con la voz sintética del Mac (Paulina, es-MX),
cuentan los términos que salen bien:

| configuración | términos bien |
|---|---|
| Whisper sin glosario (≈ dictado genérico) | 13/34 (38%) |
| + glosario en el prompt | 22/34 (64%) |
| + corrección por sonido | **30/34 (88%)** |

Falsos positivos: 1.500 líneas reales de tus workspaces pasadas por la corrección dan
~49 cambios, casi todos de mayúsculas en tus propios términos (`tsc → TSC`,
`SUPABASE → Supabase`). Antes de tocar una palabra se consulta el diccionario del
sistema (es + en, con voseo): "veraz" no se convierte en "Verus".

La voz sintética pronuncia el inglés peor que vos. **El número que vale es el de tu voz:**

```sh
eval/grabar.sh          # leés cada frase (Enter / Enter); queda en eval/mios/ (fuera de git)
eval/evaluar.py --mios
eval/falsos.py          # después de tocar la corrección: que no rompa texto normal
```

## Cómo aprende mientras la usás

1. **De lo que corregís.** Después de escribir, la app mira el campo cada 2 s (hasta que lo
   enviás o pasan 3 min). Si cambiaste algo que *suena parecido* (`SB → CV`,
   `Supaba se → Supabase`, `lang graph → LangGraph`), lo anota en `candidatas.tsv`; a la
   **2ª vez** pasa a `aprendidas.tsv` y se aplica siempre, y la palabra va al final del
   prompt (lo que más pesa). Un cambio de contenido (`bueno → perfecto`, reescribir la
   frase) **no** se aprende. Si la app no deja leer su campo, el registro lo dice.
2. **Atajo:** seleccioná el texto ya corregido y apretá **⇧⌥ derecho**: aprende de una.
3. **Glosario al día:** si tiene más de 20 h, la app lo rearma sola en segundo plano (lee
   los workspaces de `fuentes.tsv`). Si una carpeta no se puede leer (permiso de
   Documentos), aborta sin pisar el glosario bueno.
4. **Corpus para tu voz:** cada frase queda con su audio en
   `~/Library/Application Support/Dictado/corpus/` (se apaga en el menú). Es la materia
   prima para ajustar Whisper a tu voz más adelante: ver [entrenamiento/](entrenamiento/).

**Limpieza** (menú, prendida por defecto): saca muletillas (`eh…`, `mmm`), los `…` de duda,
`que que`, y junta pronombres sueltos (`revisa lo` → `revísalo`, `pásame lo` → `pásamelo`)
sólo si el corrector confirma la palabra. Verificado con `eval/falsos.py --limpiar`.

## Acta: segunda pasada de reuniones

Acta (`~/dev/acta`) transcribe en vivo con Apple Speech, que no acepta vocabulario y
escribe "lime chain" por LangChain o "Recudito" por cuadrito. Como guarda el audio de
cada canal, este motor la vuelve a transcribir al terminar:

```sh
build/Dictado.app/Contents/MacOS/Dictado --reunion ~/Documents/Acta/meetings/2026-12-03_1407-acme
```

- glosario del proyecto según el nombre (`acme` → el workspace con clave `acme` en `fuentes.tsv`);
- quita de tu canal el eco de los parlantes **midiendo** cuánto entra en esa reunión (la
  llamada llega mucho más baja que el micrófono: un umbral fijo no sirve);
- descarta lo que Whisper inventa sobre silencio ("CC por Antarctica Films Argentina",
  bucles "that we use, that we use…");
- escribe `transcripcion-whisper.md` en la carpeta de la reunión, con el formato de Acta,
  y guarda tu canal en el corpus (sin verificar).

Acta lo dispara sola al parar la grabación (`Sources/SecondPass.swift`; configurado con
`defaults write dev.joseguzman.acta secondPassBinary <este binario>`), y su MCP
`read_meeting` devuelve esta versión cuando existe. ~4 min por hora de reunión.

## Enseñarle palabras a mano

| archivo | para qué |
|---|---|
| `glosario/extra.txt` | términos que **siempre** entran (lo que sale mal y querés forzar) |
| `glosario/excluir.txt` | basura que se coló desde los workspaces |
| `correcciones.tsv` | `loquesale<TAB>loquedebeser`, exacto (para palabras comunes que Whisper elige mal: `supervise → Supabase`) |
| `~/Library/Application Support/Dictado/aprendidas.tsv` | lo aprendido de tus correcciones: borrá la línea que esté mal (menú › Ver lo aprendido) |
| `fuentes.tsv` | qué workspaces se leen y qué título de ventana activa cada uno |

Menú 🎙 › *Recargar* después de editar. *Reconstruir glosario* vuelve a leer los workspaces
(~1 min). Lo más útil es revisar cada tanto **el registro de dictados**
(`~/Library/Application Support/Dictado/registro.jsonl`, con el texto crudo y el corregido) y
llevar lo que se repite a `extra.txt` o `correcciones.tsv`.

## Cómo está hecho

```
Sources/
  main.swift      app de barra de menú, o modo línea de comandos (--archivo/--simular/--corregir/--prompt)
  App.swift       tecla ⌥ derecho, menú, Tuberia: frases → Whisper → corrección → limpieza → teclear
  Aprendizaje.swift  pares de corrección, vigía del campo, ⇧⌥, corpus
  Limpieza.swift  muletillas, "…", pronombres sueltos
  Reunion.swift   segunda pasada de Acta: m4a → eco → frases → Whisper → .md
  Audio.swift     micrófono → 16 kHz; Segmentador: corta en pausas (energía), borradores cada 0,7 s
  Whisper.swift   arranca/usa whisper-server local (modelo cargado una vez en la GPU)
  Glosario.swift  prompt según contexto + corrección por sonido
  Sistema.swift   teclear en otra app (CGEvent unicode), ventana activa (AX), HUD
glosario/
  construir.py    lee los workspaces → glosario.json + comunes.txt (ambos fuera de git)
  ortografia.swift  corrector de macOS es+en: lo que conoce, Whisper ya lo escribe bien
eval/             frases, voz sintética, tu voz, falsos positivos
entrenamiento/    estado.py (horas de corpus), cómo ajustar Whisper a tu voz
```

`build/Dictado.app/Contents/MacOS/Dictado --simular audio.wav --contexto mi-proyecto` pasa un
audio por el mismo camino que la app, a velocidad real, y muestra cuándo se escribiría cada frase.

Requisitos: `brew install whisper-cpp` y el modelo en
`~/Library/Caches/whisper.cpp/ggml-large-v3-turbo.bin` (ya están en esta máquina).

## Límites conocidos

- Las siglas deletreadas ("i-be-te" por iBT) no se arreglan.
- Si hablás 20 s sin pausa, la frase se corta igual (tope `maxFrase`).
- El borrador se reescribe con ⌫: si mientras dictás hacés clic en otro lado, los borrados
  caen ahí. Las frases ya cerradas no se tocan más.
- Whisper pone punto al final de cada frase. Si la siguiente no es una oración nueva, la unión
  pasa a minúscula, pero el punto queda.
