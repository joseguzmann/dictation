# entrenamiento: Whisper ajustado a tu voz

El glosario y la corrección arreglan **palabras**. Lo que no arreglan es cómo suena **tu**
voz: tu acento, cómo pronunciás el inglés en medio del español, las siglas deletreadas
("i-be-te"). Para eso hay que ajustar el modelo, y para ajustarlo hacen falta pares
**audio tuyo → texto correcto**. La app los junta sola:

- cada frase dictada se guarda (audio + lo que Whisper entendió + lo que se escribió);
- cuando la app ve el texto que quedó en tu campo (lo dejaste igual o lo corregiste), lo
  marca como **verificado**: ésa es la etiqueta buena;
- la segunda pasada de Acta agrega tu canal de las reuniones, **sin verificar**.

Todo en `~/Library/Application Support/Dictado/corpus/`. Nunca sale de la máquina.

```sh
./estado.py                       # cuántas horas hay, cuántas verificadas
./estado.py --exportar ~/dataset  # audio + texto verificado, listo para entrenar
```

## Cuándo

Con **menos de ~5 h verificadas** no conviene: el ajuste casi no cambia nada y puede
empeorar lo general. Al ritmo de dictado normal son algunas semanas. `estado.py` dice el
porcentaje.

## Cómo (cuando llegue)

1. Exportar el dataset.
2. LoRA sobre `openai/whisper-large-v3-turbo` en este Mac (MLX o PyTorch con MPS; con
   32 GB alcanza), separando un 10% de tus frases para medir.
3. Medir con `../eval/evaluar.py --mios` y `../eval/falsos.py` contra el modelo actual.
   **Solo se cambia si gana en tus frases y no empeora el resto.**
4. Convertir a ggml (`whisper.cpp/models/convert-h5-to-ggml.py`) y apuntar
   `Whisper.modelo` al archivo nuevo.

El paso 2 baja pesos públicos de Hugging Face (descarga, no sube nada). Tus audios no salen.
