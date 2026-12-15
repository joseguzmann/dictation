import AVFoundation

/// Segunda pasada para las reuniones de Acta: vuelve a transcribir los dos canales que Acta
/// guarda (you.m4a, them.m4a) con Whisper + glosario + corrección, y escribe
/// `transcripcion-whisper.md` dentro de la carpeta de la reunión, con el formato de Acta.
///
/// Acta en vivo sigue usando Apple Speech (rápido, frase a frase); esto es la versión buena
/// para leer después: nombres propios, mezcla español/inglés, sin muletillas.
enum Reunion {
    struct Frase { let canal: String; let inicio: Double; let audio: [Float] }

    static func procesar(carpeta: URL, glosario g: Glosario, whisper w: Whisper,
                         alCorpus: Bool, progreso: (String) -> Void) throws -> URL {
        let id = carpeta.lastPathComponent
        let nombre = id.split(separator: "-", maxSplits: 3).dropFirst(3).joined()    // "2026-12-03_1407-acme" → acme
        // contexto por el nombre de la reunión ("acme" → acme-corp, "front" → frontend).
        // Deducirlo del contenido se probó y no sirve: Apple Speech destroza justo los nombres,
        // y una reunión de trabajo usa casi sólo palabras comunes (1 término en 75 min).
        let ctx = g.workspace(paraReunion: nombre.isEmpty ? id : nombre)
        progreso("reunión \(id) · contexto: \(ctx?.nombre ?? "general")")

        let you = try leer(carpeta.appendingPathComponent("you.m4a"))
        let them = try leer(carpeta.appendingPathComponent("them.m4a"))
        progreso(String(format: "audio: vos %.1f min · ellos %.1f min", Double(you.count) / 960000, Double(them.count) / 960000))
        let youLimpio = sinEco(you, referencia: them)

        var frases: [Frase] = []
        for (canal, audio) in [("you", youLimpio), ("them", them)] {
            let seg = Segmentador()
            seg.pausa = 0.8          // en reuniones se corta en pausas más largas: frases más completas
            seg.maxFrase = 19        // la ventana de Whisper es de 20 s (Whisper.ventana)
            seg.minVoz = 20          // 0,6 s de voz: menos que eso en una reunión suele ser ruido
            seg.alCerrar = { f in frases.append(Frase(canal: canal, inicio: Double(seg.inicioFrase) / 16000, audio: f)) }
            var i = 0
            while i < audio.count { let n = min(4800, audio.count - i); seg.agregar(Array(audio[i..<(i + n)])); i += n }
            seg.vaciar()
        }
        // en tu canal, una frase hecha sobre todo de tramos silenciados como eco es un residuo
        // (Whisper lo rellena con "CC por Antarctica Films Argentina"): fuera
        let antesEco = frases.count
        frases.removeAll { f in
            guard f.canal == "you" else { return false }
            let ceros = f.audio.lazy.filter { $0 == 0 }.count
            return Double(ceros) / Double(max(1, f.audio.count)) > 0.4
        }
        progreso("residuos de eco descartados en tu canal: \(antesEco - frases.count)")
        frases.sort { $0.inicio < $1.inicio }
        progreso("\(frases.count) frases para transcribir")

        var previo: [String: String] = ["you": "", "them": ""]
        var lineas: [(Double, String, String)] = []
        let t0 = Date()
        for (k, f) in frases.enumerated() {
            let crudo = w.transcribir(f.audio, prompt: g.prompt(contexto: ctx, previo: previo[f.canal]!)) ?? ""
            if crudo.isEmpty || esRuido(crudo, g) { continue }
            let texto = Limpieza.limpiar(g.corregir(sinBucles(crudo))).texto
            guard !texto.isEmpty else { continue }
            // "." o "ENDE" sueltos: restos, no habla
            let pal = texto.split(separator: " ")
            if Glosario.plano(texto).count < 3 || (pal.count == 1 && texto == texto.uppercased()) { continue }
            previo[f.canal] = String((previo[f.canal]! + " " + texto).suffix(400))
            lineas.append((f.inicio, f.canal, texto))
            if alCorpus && f.canal == "you" {
                Corpus.guardar(id: "\(id)_\(String(format: "%07.1f", f.inicio))", audio: f.audio,
                               meta: ["fuente": "acta", "reunion": id, "inicio": f.inicio, "crudo": crudo,
                                      "final": texto, "contexto": ctx?.nombre ?? ""])
            }
            if k % 25 == 24 {
                let v = Date().timeIntervalSince(t0) / Double(k + 1)
                progreso(String(format: "  %d/%d · faltan ~%.0f s", k + 1, frases.count, v * Double(frases.count - k - 1)))
            }
        }

        // respaldo: una frase tuya que repite casi literal lo que ellos dijeron ±15 s es eco
        func trigramas(_ s: String) -> Set<String> {
            let w = s.split(separator: " ").map { Glosario.plano(String($0)) }
            return w.count < 3 ? Set(w) : Set((0..<(w.count - 2)).map { w[$0...($0 + 2)].joined(separator: " ") })
        }
        let deEllos = lineas.filter { $0.1 == "them" }.map { ($0.0, trigramas($0.2)) }
        let antes = lineas.count
        lineas.removeAll { l in
            guard l.1 == "you" else { return false }
            let t = trigramas(l.2)
            guard t.count >= 2 else { return false }
            return deEllos.contains { abs($0.0 - l.0) < 15 && Double(t.intersection($0.1).count) / Double(t.count) > 0.45 }
        }
        if antes != lineas.count { progreso("eco por texto: \(antes - lineas.count) frases tuyas que repetían las de ellos") }

        // hora de inicio: la del .md de Acta (línea con "+0000"), si no, la del nombre de la carpeta
        let base = horaInicio(carpeta: carpeta)
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        var md = "# \(nombre.isEmpty ? id : nombre) — segunda pasada (Whisper + glosario)\n\n"
        md += "Transcrito \(ISO8601DateFormatter().string(from: Date())) desde you.m4a / them.m4a · contexto: \(ctx?.nombre ?? "general")\n"
        md += "La transcripción en vivo de Acta (Apple Speech) sigue en ../\(id).md.\n\n"
        // frases seguidas del mismo canal se juntan en un párrafo, como hace Acta
        var ultimo: (canal: String, fin: Double)?
        for (ini, canal, texto) in lineas {
            if let u = ultimo, u.canal == canal, ini - u.fin < 4 {
                md.removeLast(2); md += " " + texto + "\n\n"
            } else {
                md += "[\(f.string(from: base.addingTimeInterval(ini)))] **\(canal)**: \(texto)\n\n"
            }
            ultimo = (canal, ini + 3)
        }
        let salida = carpeta.appendingPathComponent("transcripcion-whisper.md")
        try md.write(to: salida, atomically: true, encoding: .utf8)
        progreso("fragmentos descartados por no tener voz: \(w.descartados)")
        progreso(String(format: "listo en %.0f s → %@", Date().timeIntervalSince(t0), salida.path))
        return salida
    }

    /// Whisper ante música / ruido de la llamada inventa frases típicas: fuera.
    private static func esRuido(_ t: String, _ g: Glosario) -> Bool {
        let l = t.lowercased()
        let inventos = ["amara.org", "antarctica films", "subtítulos", "subtitulado", "cc por", "suscríbete", "suscribete"]
        return inventos.contains(where: l.contains) || l.hasPrefix("[") || l.hasPrefix("(") || g.esEcoDelPrompt(t)
            || Tuberia.alucinaciones.contains(l.trimmingCharacters(in: .whitespaces))
    }

    /// m4a (o cualquier formato que lea AVFoundation) → Float 16 kHz mono.
    static func leer(_ url: URL) throws -> [Float] {
        let archivo = try AVAudioFile(forReading: url)
        let fmt = archivo.processingFormat
        let destino = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        guard let conv = AVAudioConverter(from: fmt, to: destino) else { throw NSError(domain: "dictado", code: 4) }
        var salida: [Float] = []
        salida.reserveCapacity(Int(Double(archivo.length) * 16000 / fmt.sampleRate) + 1024)
        let bloque: AVAudioFrameCount = 65536
        var fin = false
        while !fin {
            guard let out = AVAudioPCMBuffer(pcmFormat: destino, frameCapacity: AVAudioFrameCount(Double(bloque) * 16000 / fmt.sampleRate) + 1024)
            else { break }
            var err: NSError?
            let estado = conv.convert(to: out, error: &err) { _, st in
                guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: bloque) else { st.pointee = .endOfStream; return nil }
                do { try archivo.read(into: buf, frameCount: bloque) } catch { st.pointee = .endOfStream; return nil }
                if buf.frameLength == 0 { st.pointee = .endOfStream; return nil }
                st.pointee = .haveData; return buf
            }
            if let p = out.floatChannelData?[0], out.frameLength > 0 {
                salida.append(contentsOf: UnsafeBufferPointer(start: p, count: Int(out.frameLength)))
            }
            if estado == .endOfStream || estado == .error || out.frameLength == 0 { fin = true }
        }
        return salida
    }

    /// Tu micrófono capta lo que suena por los parlantes. La llamada (process tap) llega MUCHO
    /// más baja que el micrófono, así que no sirve un umbral fijo: se MIDE cuánto entra el eco
    /// en esta reunión (mediana de vos−ellos cuando ellos suenan: casi siempre es eco, porque
    /// mientras hablan solés callar) y se silencia lo que no supera ese nivel por 6 dB.
    static func sinEco(_ you: [Float], referencia them: [Float]) -> [Float] {
        let marco = 480
        func db(_ a: [Float], _ i: Int) -> Float {
            guard i < a.count else { return -100 }
            var e: Float = 0
            let fin = min(a.count, i + marco)
            for k in i..<fin { e += a[k] * a[k] }
            return 10 * log10(e / Float(max(1, fin - i)) + 1e-10)
        }
        let n = you.count / marco + 1
        var dY = [Float](repeating: -100, count: n), dT = dY, activo = [Bool](repeating: false, count: n)
        var piso: Float = -60
        for f in 0..<n {
            dY[f] = db(you, f * marco); dT[f] = db(them, f * marco)
            piso += (dT[f] < piso ? 0.3 : 0.005) * (dT[f] - piso)
            activo[f] = dT[f] > max(piso + 10, -65)
        }
        let difs = (0..<n).filter { activo[$0] }.map { dY[$0] - dT[$0] }.sorted()
        let ganancia = difs.isEmpty ? 0 : difs[difs.count / 2]
        var out = you
        // se silencia también 150 ms después: la cola de la reverberación
        var hasta = -1
        for f in 0..<n {
            if activo[f] && dY[f] < dT[f] + ganancia + 6 { hasta = f + 5 }
            if f <= hasta { for k in (f * marco)..<min(you.count, (f + 1) * marco) { out[k] = 0 } }
        }
        return out
    }

    /// Whisper a veces entra en bucle ("that we use, that we use, that we use…"):
    /// una secuencia de 3+ palabras repetida 3+ veces seguidas queda una sola vez.
    static func sinBucles(_ t: String) -> String {
        var p = t.split(separator: " ").map(String.init)
        var cambio = true
        while cambio {
            cambio = false
            for largo in stride(from: min(12, p.count / 3), through: 3, by: -1) {
                var i = 0
                while i + largo * 3 <= p.count {
                    let bloque = p[i..<(i + largo)].map { Glosario.plano($0) }
                    var reps = 1
                    while i + largo * (reps + 1) <= p.count && p[(i + largo * reps)..<(i + largo * (reps + 1))].map({ Glosario.plano($0) }) == bloque { reps += 1 }
                    if reps >= 3 { p.removeSubrange((i + largo)..<(i + largo * reps)); cambio = true } else { i += 1 }
                }
            }
        }
        return p.joined(separator: " ")
    }

    static func horaInicio(carpeta: URL) -> Date {
        let md = carpeta.deletingLastPathComponent().appendingPathComponent(carpeta.lastPathComponent + ".md")
        if let s = try? String(contentsOf: md, encoding: .utf8),
           let l = s.split(separator: "\n").prefix(5).first(where: { $0.contains("+0000") }) {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
            if let d = f.date(from: String(l).trimmingCharacters(in: .whitespaces)) { return d }
        }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd_HHmm"
        return f.date(from: String(carpeta.lastPathComponent.prefix(15))) ?? Date()
    }
}
