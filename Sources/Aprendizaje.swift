import AppKit
import ApplicationServices

/// Aprende de lo que corregís a mano después de dictar.
///
/// Un par (lo que salió → lo que escribiste) se guarda como CANDIDATO; cuando se repite
/// 2 veces pasa a `aprendidas.tsv` y desde ahí se aplica siempre (y la palabra entra al
/// prompt). Una sola edición puede ser que cambiaste de idea, no que te entendió mal.
/// El atajo manual (seleccionar + ⇧⌥ derecho) aprende de una, porque es intencional.
enum Aprendizaje {
    struct Par: Hashable { let de: String; let a: String }

    static var candidatasURL: URL { Glosario.datos.appendingPathComponent("candidatas.tsv") }
    static let vecesParaAprender = 2

    // MARK: diferencias

    /// Pares de corrección entre lo dictado y lo editado. Vacío si es otra frase.
    static func pares(dictado: String, editado: String, glosario: Glosario) -> [Par] {
        let a = palabras(dictado), b = palabras(editado)
        guard !a.isEmpty, !b.isEmpty else { return [] }
        let ops = opcodes(a.map(Glosario.plano), b.map(Glosario.plano))
        let iguales = ops.filter { $0.tag == "=" }.reduce(0) { $0 + ($1.i2 - $1.i1) }
        // si cambió más de la mitad, la reescribiste: no hay nada que aprender
        guard Double(iguales) / Double(max(a.count, b.count)) >= 0.5 else { return [] }
        var out: [Par] = []
        for o in ops {
            if o.tag == "=" {
                // misma palabra con otra forma: "cv" → "CV", "Langgraph" → "LangGraph"
                for k in 0..<(o.i2 - o.i1) {
                    let x = a[o.i1 + k], y = b[o.j1 + k]
                    if x != y && x.lowercased() != y.lowercased() || (x != y && formaDeNombre(y) && !formaDeNombre(x)) {
                        out.append(Par(de: x, a: y))
                    }
                }
                continue
            }
            guard o.tag == "~", o.i2 - o.i1 <= 3, o.j2 - o.j1 <= 3 else { continue }
            let de = a[o.i1..<o.i2].joined(separator: " "), al = b[o.j1..<o.j2].joined(separator: " ")
            guard de != al else { continue }
            // mismas letras, otro espaciado: "lang graph" → "LangGraph", "Supaba se" → "Supabase"
            if Glosario.plano(de) == Glosario.plano(al) { out.append(Par(de: de, a: al)); continue }
            // "Langfuse" → "Lang", "logs" → "lo": no es una corrección, estabas borrando
            if Glosario.plano(de).hasPrefix(Glosario.plano(al)) { continue }
            // ¿error de oído o cambio de contenido? Un error de oído SUENA parecido,
            // o pone un nombre que Whisper no conocía.
            let sim = Glosario.similitud(Glosario.fonetica(de), Glosario.fonetica(al))
            let nombreNuevo = al.split(separator: " ").contains { !glosario.esComun(String($0)) || formaDeNombre(String($0)) }
            if sim >= 0.5 || (nombreNuevo && sim >= 0.25) { out.append(Par(de: de, a: al)) }
        }
        return out
    }

    /// CV, YouTrack, Supabase a mitad de frase: forma de nombre propio / sigla.
    static func formaDeNombre(_ w: String) -> Bool {
        w.count >= 2 && (w == w.uppercased() && w.contains(where: \.isLetter) || w.dropFirst().contains(where: \.isUppercase))
    }

    static func palabras(_ s: String) -> [String] {
        s.split(whereSeparator: { $0.isWhitespace }).map {
            String($0).trimmingCharacters(in: CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "-")))
        }.filter { !$0.isEmpty }
    }

    struct Op { let tag: Character; let i1: Int, i2: Int, j1: Int, j2: Int }

    /// Como difflib: "=" igual, "~" reemplazo/inserción/borrado. LCS por palabras.
    static func opcodes(_ a: [String], _ b: [String]) -> [Op] {
        let n = a.count, m = b.count
        var L = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                L[i][j] = a[i] == b[j] ? L[i + 1][j + 1] + 1 : max(L[i + 1][j], L[i][j + 1])
            }
        }
        var ops: [Op] = []
        var i = 0, j = 0, si = 0, sj = 0
        func cerrarCambio() { if si < i || sj < j { ops.append(Op(tag: "~", i1: si, i2: i, j1: sj, j2: j)) } }
        while i < n && j < m {
            if a[i] == b[j] {
                cerrarCambio()
                let ei = i, ej = j
                while i < n && j < m && a[i] == b[j] { i += 1; j += 1 }
                ops.append(Op(tag: "=", i1: ei, i2: i, j1: ej, j2: j))
                si = i; sj = j
            } else if L[i + 1][j] >= L[i][j + 1] { i += 1 } else { j += 1 }
        }
        i = n; j = m
        cerrarCambio()
        return ops
    }

    /// Dentro de un texto largo (el campo entero), el tramo que corresponde a lo dictado.
    /// Devuelve el tramo y qué tanto se parece (0…1).
    static func ubicar(_ dictado: String, en campo: String) -> (String, Double)? {
        if campo.contains(dictado) { return (dictado, 1) }
        let d = palabras(dictado), c = palabras(campo)
        guard !d.isEmpty, !c.isEmpty, c.count <= 4000 else { return nil }
        let dp = d.map(Glosario.plano), cp = c.map(Glosario.plano)
        let ops = opcodes(dp, cp).filter { $0.tag == "=" }
        guard let primero = ops.first, let ultimo = ops.last else { return nil }
        // el tramo va del primer al último bloque igual, estirado por lo no emparejado de los bordes
        let desde = max(0, primero.j1 - primero.i1)
        let hasta = min(c.count, ultimo.j2 + (d.count - ultimo.i2))
        let tramo = Array(c[desde..<hasta])
        let iguales = ops.reduce(0) { $0 + ($1.i2 - $1.i1) }
        return (tramo.joined(separator: " "), Double(iguales) / Double(max(d.count, tramo.count)))
    }

    // MARK: memoria

    /// Suma los pares a candidatas; los que llegan a 2 (o manuales) pasan a aprendidas.
    /// Devuelve los que se aprendieron ahora.
    @discardableResult
    /// Tiene al menos una letra o número (no "", "┃", "→", "$0.06").
    static func esTexto(_ s: String) -> Bool { s.contains { $0.isLetter } }

    static func registrar(_ pares: [Par], manual: Bool) -> [Par] {
        let pares = pares.filter { esTexto($0.de) && esTexto($0.a) }
        guard !pares.isEmpty else { return [] }
        var cand = leerTSV(candidatasURL)          // de → (a, veces)
        let ya = Set(leerTSV(Glosario.aprendidasURL).map { Par(de: $0.key, a: $0.value.0) })
        var nuevos: [Par] = []
        for p in pares where !ya.contains(p) {
            let veces = (cand[p.de]?.0 == p.a ? cand[p.de]!.1 : 0) + 1
            if manual || veces >= vecesParaAprender {
                nuevos.append(p); cand[p.de] = nil
            } else {
                cand[p.de] = (p.a, veces)
            }
        }
        escribirTSV(candidatasURL, cand, cabecera: "# lo que salió\tlo que escribiste\tveces  (a las \(vecesParaAprender) pasa a aprendidas.tsv)")
        if !nuevos.isEmpty {
            var linea = ""
            if !FileManager.default.fileExists(atPath: Glosario.aprendidasURL.path) {
                linea += "# Aprendido de tus correcciones. Formato de correcciones.tsv. Borrá la línea que esté mal.\n"
            }
            for p in nuevos { linea += "\(p.de)\t\(p.a)\t\(ISO8601DateFormatter().string(from: Date()))\n" }
            agregar(linea, a: Glosario.aprendidasURL)
        }
        return nuevos
    }

    private static func leerTSV(_ u: URL) -> [String: (String, Int)] {
        guard let s = try? String(contentsOf: u, encoding: .utf8) else { return [:] }
        var d: [String: (String, Int)] = [:]
        for l in s.split(separator: "\n") where !l.hasPrefix("#") {
            let p = l.split(separator: "\t").map(String.init)
            if p.count >= 2 { d[p[0]] = (p[1], p.count >= 3 ? Int(p[2]) ?? 1 : 1) }
        }
        return d
    }

    private static func escribirTSV(_ u: URL, _ d: [String: (String, Int)], cabecera: String) {
        let cuerpo = d.sorted { $0.key < $1.key }.map { "\($0.key)\t\($0.value.0)\t\($0.value.1)" }.joined(separator: "\n")
        try? (cabecera + "\n" + cuerpo + "\n").write(to: u, atomically: true, encoding: .utf8)
    }

    static func agregar(_ texto: String, a u: URL) {
        let d = texto.data(using: .utf8)!
        if let h = try? FileHandle(forWritingTo: u) { h.seekToEndOfFile(); h.write(d); try? h.close() }
        else { try? d.write(to: u) }
    }

    // MARK: leer lo que hay en la otra app

    static func elementoConFoco() -> AXUIElement? {
        let sis = AXUIElementCreateSystemWide()
        var e: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sis, kAXFocusedUIElementAttribute as CFString, &e) == .success, let e
        else { return nil }
        return (e as! AXUIElement)
    }

    static func valor(_ e: AXUIElement) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &v) == .success else { return nil }
        return v as? String
    }

    /// El texto seleccionado en la app activa: por accesibilidad, o con ⌘C si la app no la expone.
    static func seleccion() -> String? {
        if let e = elementoConFoco() {
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(e, kAXSelectedTextAttribute as CFString, &v) == .success,
               let s = v as? String, !s.isEmpty { return s }
        }
        let pb = NSPasteboard.general
        let antes = pb.string(forType: .string)
        let cambio = pb.changeCount
        let src = CGEventSource(stateID: .privateState)
        for abajo in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: 8, keyDown: abajo)   // C
            e?.flags = .maskCommand
            e?.setIntegerValueField(.eventSourceUserData, value: Escritor.marca)
            e?.post(tap: .cgSessionEventTap)
        }
        var copiado: String?
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.025)
            if pb.changeCount != cambio { copiado = pb.string(forType: .string); break }
        }
        if copiado != nil, let antes { pb.clearContents(); pb.setString(antes, forType: .string) }
        return copiado
    }
}

/// Después de dictar, mira el campo donde se escribió hasta que lo enviás o pasan 3 min,
/// y aprende de lo que hayas corregido en el medio.
final class Vigia {
    private var elemento: AXUIElement?
    private var dictado = ""
    private var ultimaVersion: String?
    private var vistaAntes: String?          // la lectura anterior: sólo cuenta lo que quedó quieto
    private var inicio = Date()
    private var timer: Timer?
    private let glosario: Glosario
    var alAprender: (([Aprendizaje.Par]) -> Void)?
    var log: ((String) -> Void)?
    var alVerificar: ((String) -> Void)?     // texto final que quedó (para el corpus)

    init(glosario: Glosario) { self.glosario = glosario }

    /// Se llama con todo lo escrito en el dictado, cada vez que se escribe una frase.
    func seguir(_ texto: String) {
        if elemento == nil {
            elemento = Aprendizaje.elementoConFoco()
            if let e = elemento, Aprendizaje.valor(e) == nil { log?("vigía: esta app no deja leer el campo (usá ⇧⌥ para enseñar)") }
        }
        dictado = texto.trimmingCharacters(in: .whitespaces)
        inicio = Date()
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.mirar() }
        }
    }

    private func mirar() {
        guard let e = elemento, !dictado.isEmpty else { cerrar(); return }
        if Date().timeIntervalSince(inicio) > 180 { cerrar(); return }
        guard let v = Aprendizaje.valor(e) else { cerrar(); return }
        if let (tramo, parecido) = Aprendizaje.ubicar(dictado, en: v), parecido >= 0.6 {
            // igual en dos lecturas seguidas (2 s): no estás a mitad de escribir o de borrar
            if tramo == vistaAntes { ultimaVersion = tramo }
            vistaAntes = tramo
        } else if ultimaVersion != nil {
            cerrar()                              // ya no está: lo enviaste o lo borraste
        }
    }

    /// Termina de mirar y aprende de la última versión vista. (También al empezar otro dictado.)
    func cerrar() {
        timer?.invalidate(); timer = nil
        defer { elemento = nil; dictado = ""; ultimaVersion = nil; vistaAntes = nil }
        guard let editado = ultimaVersion, !dictado.isEmpty else { return }
        alVerificar?(editado)
        guard editado != dictado else { return }
        let pares = Aprendizaje.pares(dictado: dictado, editado: editado, glosario: glosario)
        log?("vigía: editaste «\(dictado.suffix(60))» → «\(editado.suffix(60))»; pares: \(pares.map { "\($0.de)→\($0.a)" })")
        let nuevos = Aprendizaje.registrar(pares, manual: false)
        if !nuevos.isEmpty { alAprender?(nuevos) }
    }
}

/// Cada frase dictada: su audio y sus textos, para afinar Whisper a tu voz más adelante.
/// Todo en ~/Library/Application Support/Dictado/corpus (nunca sale de la máquina).
enum Corpus {
    static var dir: URL { Glosario.datos.appendingPathComponent("corpus") }
    static var activo: Bool {
        get { UserDefaults.standard.object(forKey: "guardarAudio") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "guardarAudio") }
    }

    static func guardar(id: String, audio: [Float], meta: [String: Any]) {
        guard activo else { return }
        let dia = dir.appendingPathComponent(String(id.prefix(10)))
        try? FileManager.default.createDirectory(at: dia, withIntermediateDirectories: true)
        try? Whisper.wav(audio).write(to: dia.appendingPathComponent(id + ".wav"))
        var m = meta; m["id"] = id; m["seg"] = Double(audio.count) / 16000
        if let d = try? JSONSerialization.data(withJSONObject: m, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: dia.appendingPathComponent(id + ".json"))
        }
    }

    /// Marca el texto que quedó en tu app como verificado (lo viste y lo dejaste así o lo corregiste).
    static func verificar(ids: [String], textoFinal: String, escritos: [String]) {
        // reparte el texto final entre las frases: si la frase está tal cual, se confirma; si no,
        // se le aplican las correcciones aprendidas de esta edición
        for (id, escrito) in zip(ids, escritos) {
            let u = dir.appendingPathComponent(String(id.prefix(10))).appendingPathComponent(id + ".json")
            guard let d = try? Data(contentsOf: u), var m = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
            else { continue }
            let limpio = escrito.trimmingCharacters(in: .whitespaces)
            if textoFinal.contains(limpio) { m["verificado"] = limpio }
            else if let (tramo, p) = Aprendizaje.ubicar(limpio, en: textoFinal), p >= 0.6 { m["verificado"] = tramo }
            if let d2 = try? JSONSerialization.data(withJSONObject: m, options: [.prettyPrinted, .sortedKeys]) { try? d2.write(to: u) }
        }
    }
}
