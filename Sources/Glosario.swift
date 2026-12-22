import AppKit

/// Tu vocabulario: arma el prompt de Whisper según el contexto y corrige la salida.
///
/// Dos palancas, en este orden:
///  1. PROMPT: Whisper sesga su escritura hacia las palabras que ve en el prompt.
///     Entra ~60 términos (medido: 25 rinde menos y 120 se trunca). Whisper se queda con
///     el FINAL del prompt si es largo, así que lo más importante va al final.
///  2. CORRECCIÓN: lo que igual sale mal ("Supaba se", "U-Track") se compara por sonido contra
///     el glosario y se reemplaza. Determinista, nada de LLM reescribiendo la frase.
final class Glosario {
    struct Termino { let texto: String; let clave: String; let score: Double }
    struct Workspace { let nombre: String; let claves: [String]; let terminos: [String] }

    private(set) var workspaces: [Workspace] = []
    private(set) var global: [String] = []
    private var difusos: [Termino] = []            // destinos de la corrección por sonido
    private var exactos: [(patron: NSRegularExpression, reemplazo: String)] = []   // correcciones.tsv
    private var comunes = Set<String>()
    private var terminosSet = Set<String>()
    private var formaPorPlano: [String: (texto: String, score: Double)] = [:]   // "supabase" -> Supabase
    /// Palabras de función: nunca forman parte de un nombre ("Oc de" no es OCDE).
    private static let funcion: Set<String> = ["de", "del", "el", "la", "los", "las", "en", "y", "a", "al", "o", "u",
        "que", "con", "por", "para", "un", "una", "se", "su", "mi", "tu", "es", "lo", "le", "no", "si",
        "the", "to", "of", "and", "in", "on", "a", "an", "is", "it", "for", "at", "or", "we", "i"]

    /// Lo que la app aprende y guarda (registro, aprendidas, corpus): fuera del repo.
    static let datos: URL = {
        let d = ProcessInfo.processInfo.environment["DICTADO_DATOS"].map { URL(fileURLWithPath: $0) }   // pruebas
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Dictado")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    static var aprendidasURL: URL { datos.appendingPathComponent("aprendidas.tsv") }

    /// Palabras que corregiste a mano: van al FINAL del prompt (máxima prioridad).
    private(set) var aprendidos: [String] = []
    private var firmas: [String: Date] = [:]

    let dir: URL
    init(dir: URL) { self.dir = dir; recargar() }

    private var archivosVigilados: [URL] {
        [dir.appendingPathComponent("glosario/glosario.json"), dir.appendingPathComponent("correcciones.tsv"),
         Glosario.aprendidasURL]
    }

    /// Recarga sólo si algo cambió en disco (el glosario nocturno, una corrección aprendida).
    @discardableResult
    func recargarSiCambio() -> Bool {
        var nuevas: [String: Date] = [:]
        for u in archivosVigilados {
            nuevas[u.path] = (try? FileManager.default.attributesOfItem(atPath: u.path)[.modificationDate] as? Date) ?? .distantPast
        }
        guard nuevas != firmas else { return false }
        recargar()
        return true
    }

    func recargar() {
        for u in archivosVigilados {
            firmas[u.path] = (try? FileManager.default.attributesOfItem(atPath: u.path)[.modificationDate] as? Date) ?? .distantPast
        }
        workspaces = []; global = []; difusos = []; exactos = []; comunes = []; terminosSet = []; formaPorPlano = [:]
        aprendidos = []
        let g = dir.appendingPathComponent("glosario/glosario.json")
        if let d = try? Data(contentsOf: g),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            global = j["global"] as? [String] ?? []
            var mejor: [String: Double] = [:]
            for w in j["workspaces"] as? [[String: Any]] ?? [] {
                let ts = (w["terminos"] as? [[String: Any]] ?? [])
                workspaces.append(Workspace(nombre: w["nombre"] as? String ?? "?",
                                            claves: w["claves"] as? [String] ?? [],
                                            terminos: ts.compactMap { $0["t"] as? String }))
                for t in ts { if let s = t["t"] as? String { mejor[s] = max(mejor[s] ?? 0, t["score"] as? Double ?? 0) } }
            }
            for (t, s) in mejor {
                terminosSet.insert(Glosario.plano(t))
                let k = Glosario.fonetica(t)
                // siglas cortas (FER, CRM) matchean cualquier cosa: no son destino difuso
                if k.count >= 4 { difusos.append(Termino(texto: t, clave: k, score: s)) }
            }
            difusos.sort { $0.score > $1.score }
            // la forma de más puntaje gana (DYNECRON vs Dynecron); también las de 3 letras
            for (t, sc) in mejor.sorted(by: { $0.value < $1.value }) { formaPorPlano[Glosario.plano(t)] = (t, sc) }
        }
        if let c = try? String(contentsOf: dir.appendingPathComponent("glosario/comunes.txt"), encoding: .utf8) {
            comunes = Set(c.split(separator: "\n").map { Glosario.minus(String($0)) })
        }
        // correcciones.tsv (a mano) y aprendidas.tsv (de tus correcciones): mismo formato
        for (url, esAprendida) in [(dir.appendingPathComponent("correcciones.tsv"), false), (Glosario.aprendidasURL, true)] {
            guard let c = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for linea in c.split(separator: "\n") where !linea.hasPrefix("#") {
                // sin omitir columnas vacías: "\t┃\tfecha" corría la fecha al lugar del destino
                let p = linea.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard p.count >= 2, Aprendizaje.esTexto(p[0]), Aprendizaje.esTexto(p[1]) else { continue }
                let destino = p[1].trimmingCharacters(in: .whitespaces)
                // no dentro de códigos: "SB-5302" no es un CV
                let pat = "(?<![\\p{L}\\p{N}-])" + NSRegularExpression.escapedPattern(for: p[0]) + "(?![\\p{L}\\p{N}]|-[\\p{L}\\p{N}])"
                if let re = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]) {
                    exactos.append((re, destino))
                }
                // lo aprendido que no es palabra común entra al prompt y es destino de la corrección
                if esAprendida, !destino.split(separator: " ").allSatisfy({ comunes.contains(Glosario.minus(String($0))) }) {
                    if !aprendidos.contains(destino) { aprendidos.append(destino) }
                    terminosSet.insert(Glosario.plano(destino))
                    let k = Glosario.fonetica(destino)
                    if k.count >= 4 { difusos.insert(Termino(texto: destino, clave: k, score: 1000), at: 0) }
                    formaPorPlano[Glosario.plano(destino)] = (destino, 1000)
                }
            }
        }
    }

    // MARK: contexto

    /// El workspace cuyas claves aparecen en el título de la ventana activa (o nil).
    func workspace(para titulo: String) -> Workspace? {
        let t = titulo.lowercased()
        var mejor: (Workspace, Int)?
        for w in workspaces {
            for c in w.claves where t.contains(c) {
                if mejor == nil || c.count > mejor!.1 { mejor = (w, c.count) }
            }
        }
        return mejor?.0
    }

    func workspace(nombre: String) -> Workspace? { workspaces.first { $0.nombre == nombre } }

    /// Para reuniones de Acta: el nombre es corto ("acme", "front"), así que también vale
    /// que una palabra del nombre sea el comienzo de una clave.
    func workspace(paraReunion nombre: String) -> Workspace? {
        if let w = workspace(para: nombre) { return w }
        let palabras = nombre.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init).filter { $0.count >= 4 }
        return workspaces.first { w in w.claves.contains { c in palabras.contains { c.hasPrefix($0) } } }
    }

    /// Prompt para Whisper: globales primero, los del contexto al final (lo que sobrevive
    /// si se trunca), y la cola de lo último dictado para que la frase continúe.
    func prompt(contexto: Workspace?, previo: String, maxTerminos: Int = 60) -> String {
        var orden: [String] = []
        var vistos = Set<String>()
        // los nombres de carpeta en minúscula con guion (agent-evals-architecture, eval-gate) no van:
        // Whisper imita el estilo y escribe "input-guard". La corrección igual los conoce.
        func esSlug(_ t: String) -> Bool { t.contains("-") && t == t.lowercased() }
        let ctx = Array((contexto?.terminos ?? []).filter { !esSlug($0) }.prefix(35))
        for t in global where orden.count < maxTerminos - ctx.count && !esSlug(t) {
            if !ctx.contains(t), vistos.insert(t.lowercased()).inserted { orden.append(t) }
        }
        orden.reverse()                                   // menos importante primero
        for t in ctx.reversed() where vistos.insert(t.lowercased()).inserted { orden.append(t) }
        for t in aprendidos.suffix(20) {               // lo que corregiste a mano: lo último, lo que más pesa
            if let i = orden.firstIndex(where: { $0.lowercased() == t.lowercased() }) { orden.remove(at: i) }
            orden.append(t)
        }
        var p = orden.joined(separator: ", ") + "."
        let cola = previo.split(separator: " ").suffix(25).joined(separator: " ")
        if !cola.isEmpty { p += " " + cola }
        return p
    }

    // MARK: corrección

    /// Whisper a veces une con guion lo que dijiste por separado ("13-valds"), sobre todo si el
    /// vocabulario tiene muchos nombres con guion (por eso ésos ya no van al prompt).
    func sinGuionesInventados(_ t: String) -> String {
        let re = try! NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}/_.-])([\\p{L}\\p{N}]+)-([\\p{L}\\p{N}]+)(?![\\p{L}\\p{N}/_-])")
        var s = t
        for m in re.matches(in: t, range: NSRange(t.startIndex..., in: t)).reversed() {
            guard let todo = Range(m.range, in: t), let ra = Range(m.range(at: 1), in: t), let rb = Range(m.range(at: 2), in: t) else { continue }
            let a = String(t[ra]), b = String(t[rb])
            if formaPorPlano[Glosario.plano(a + b)] != nil { continue }          // es tuyo: flow-core, pet-vet
            // sólo "13-valds": número + palabra en minúscula de 4+ letras. No "26-nov", "SPEC-293",
            // "CA-4" ni compuestos como "off-domain" (medido con eval/falsos.py sobre tu texto real)
            if a.allSatisfy(\.isNumber), b.count >= 4, b == b.lowercased(), b.allSatisfy(\.isLetter) {
                s.replaceSubrange(todo, with: a + " " + b)
            }
        }
        return s
    }

    func corregir(_ entrada: String) -> String {
        var s = sinGuionesInventados(entrada)
        for (re, r) in exactos {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s),
                                            withTemplate: NSRegularExpression.escapedTemplate(for: r))
        }
        return corregirPorSonido(s)
    }

    private struct Pal { let rango: Range<String.Index>; let texto: String; let bloqueada: Bool }

    private func corregirPorSonido(_ s: String) -> String {
        // trozos con / @ : o un punto entre letras (rutas, URLs, mails, Next.js) no se tocan
        var bloqueos: [Range<String.Index>] = []
        let reB = try! NSRegularExpression(pattern: "\\S*(?:[/@:]|[\\p{L}\\p{N}]\\.[\\p{L}\\p{N}])\\S*")
        for m in reB.matches(in: s, range: NSRange(s.startIndex..., in: s)) { if let r = Range(m.range, in: s) { bloqueos.append(r) } }
        let re = try! NSRegularExpression(pattern: "[\\p{L}\\p{N}]+(?:-[\\p{L}\\p{N}]+)*")
        let pals: [Pal] = re.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap {
            guard let r = Range($0.range, in: s) else { return nil }
            let t = String(s[r])
            // lowerCamel (useInventoryItems) es código, no algo dictado
            let camel = t.first?.isLowercase == true && t.dropFirst(2).contains(where: \.isUppercase)
            let b = camel || t.contains(where: \.isNumber) || bloqueos.contains { $0.overlaps(r) }
            return Pal(rango: r, texto: t, bloqueada: b)
        }
        // pals[k] y pals[k+1] pueden ir en un mismo nombre sólo si los separa UN espacio
        func pegadas(_ k: Int) -> Bool { s[pals[k].rango.upperBound..<pals[k + 1].rango.lowerBound] == " " }
        // Todos los spans candidatos (1-3 palabras); después se eligen de mejor a peor
        // sin solaparse. Así "de Supaba" (0,75) no le gana a "Supaba" (1,0).
        var cands: [(i: Int, n: Int, t: String, sim: Double, dePrefijo: Bool)] = []
        for i in 0..<pals.count {
            for n in 1...3 where i + n <= pals.count {
                if pals[i..<(i + n)].contains(where: \.bloqueada) { break }
                if n > 1 && !pegadas(i + n - 2) { break }
                let span = pals[i..<(i + n)].map(\.texto)
                if let (t, sim) = candidato(span) { cands.append((i, n, t, sim, false)) }
                // "del anfuse" = "de Langfuse": la l de "del" es la del nombre
                if span[0].lowercased() == "del", n >= 2 {
                    var sp = Array(span.dropFirst()); sp[0] = "l" + sp[0]
                    // sólo si la palabra sola NO es ya el término ("del Langfuse" queda igual)
                    if !esPalabraReal(span[1]), candidato([span[1]]) == nil,
                       !terminosSet.contains(Glosario.plano(span[1])),
                       let (t, sim) = candidato(sp), sim >= 0.85 {
                        cands.append((i, n, t, sim, true))
                    }
                }
            }
        }
        cands.sort { $0.sim != $1.sim ? $0.sim > $1.sim : $0.n < $1.n }
        var usado = [Bool](repeating: false, count: pals.count)
        var reemplazos: [(Range<String.Index>, String)] = []
        for c in cands where !usado[c.i..<(c.i + c.n)].contains(true) {
            for k in c.i..<(c.i + c.n) { usado[k] = true }
            let r = pals[c.i].rango.lowerBound..<pals[c.i + c.n - 1].rango.upperBound
            let t = c.dePrefijo ? "de " + c.t : c.t
            if String(s[r]) != t { reemplazos.append((r, t)) }
        }
        reemplazos.sort { $0.0.lowerBound < $1.0.lowerBound }
        var out = s
        for (r, t) in reemplazos.reversed() { out.replaceSubrange(r, with: t) }
        return out
    }

    /// El término del glosario que "suena" como estas palabras, si lo hay.
    private func candidato(_ palabras: [String]) -> (String, Double)? {
        let unido = palabras.joined(separator: " ")
        let plano = Glosario.plano(unido)
        // palabras de función cortan el nombre ("Oc de" no es OCDE)... salvo que Whisper haya
        // partido un nombre: "Supaba se" / "su pavase" suenan EXACTO a Supabase y el fragmento no existe
        if palabras.count > 1 && palabras.contains(where: { Glosario.funcion.contains(Glosario.minus($0)) }) {
            let k = Glosario.fonetica(unido)
            let fragmento = palabras.contains { $0.count >= 4 && !esPalabraReal($0) }
            guard fragmento, difusos.contains(where: { $0.clave == k }) else { return nil }
        }
        // "full-stack", "production-grade": compuesto de palabras comunes = palabra común
        let esConocida: (String) -> Bool = { w in
            if self.terminosSet.contains(Glosario.plano(w)) { return true }
            // "e-mail": sin el guion es una palabra real
            if w.contains("-"), self.esPalabraReal(w.replacingOccurrences(of: "-", with: "")) { return true }
            // "U-Track": una letra suelta no cuenta como palabra
            return w.split(separator: "-").allSatisfy { $0.count >= 2 && self.esPalabraReal(String($0)) }
        }
        // una palabra común ("says", "OpenAI", "codas") nunca se toca;
        // varias se juntan ("su pavase" → Supabase) sólo si alguna NO existe
        let soloComunes = palabras.allSatisfy { w in w.split(separator: "-").allSatisfy { $0.count >= 2 && esPalabraReal(String($0)) } }
        if palabras.allSatisfy(esConocida) && !(palabras.count == 1 && formaPorPlano[plano] != nil && !soloComunes) { return nil }
        let clave = Glosario.fonetica(unido)
        if let forma = formaPorPlano[plano] {
            // "dia" no es la sigla DIA: si es palabra común, se deja como está
            if soloComunes { return nil }
            // "Edis" existe (un nombre, poco usado), pero una sigla tuya que suena igual pesa 10 veces más
            if let otro = difusos.first(where: { $0.clave == clave }), otro.score > 3 * forma.score {
                return otro.texto == unido ? nil : (otro.texto, 1.0)
            }
            // sólo se sube a la forma del glosario, nunca se baja ("Hands-on" queda)
            if forma.texto == forma.texto.lowercased() && forma.texto.lowercased() == unido.lowercased() { return nil }
            return forma.texto == unido ? nil : (forma.texto, 1.0)
        }
        guard clave.count >= 4 else { return nil }
        let umbral: Double
        switch clave.count {
        case ..<5: umbral = 1.0
        case 5...7: umbral = 0.8
        default: umbral = 0.75
        }
        let req = umbral
        var mejor: (String, Double)?
        for t in difusos {
            if abs(t.clave.count - clave.count) > 3 { continue }
            // tiene que arrancar con el mismo sonido (bytecode ≠ LeetCode); dos vocales valen (U-Track ≈ YouTrack)
            if let a = clave.first, let b = t.clave.first, a != b && !("aeiou".contains(a) && "aeiou".contains(b)) { continue }
            let sim = Glosario.similitud(clave, t.clave)
            guard sim >= req else { continue }
            // un borde común ("de", "el", "the") tiene que ser parte del sonido del término:
            // "Lang Graf" sí (lang ⊂ langgraph), "de Supaba" no
            if palabras.count > 1 && sim < 1 {
                let pri = Glosario.fonetica(palabras.first!), ult = Glosario.fonetica(palabras.last!)
                if esPalabraReal(palabras.first!) && !t.clave.hasPrefix(pri) { continue }
                if esPalabraReal(palabras.last!) && !t.clave.hasSuffix(ult) { continue }
            }
            if mejor == nil || sim > mejor!.1 { mejor = (t.texto, sim) }
        }
        return mejor
    }

    /// Palabra normal (no nombre propio): sirve para decidir si va en minúscula al unir frases.
    func esComun(_ w: String) -> Bool { comunes.contains(Glosario.minus(w)) && formaPorPlano[Glosario.plano(w)] == nil }

    /// ¿El texto es el glosario regurgitado? (Whisper a veces devuelve el prompt ante silencio)
    func esEcoDelPrompt(_ t: String) -> Bool {
        let partes = t.split(separator: ",").map { Glosario.plano(String($0)) }.filter { !$0.isEmpty }
        guard partes.count >= 3 else { return false }
        return partes.filter { terminosSet.contains($0) }.count * 2 >= partes.count
    }

    // MARK: diccionario del sistema

    private var cacheReal: [String: Bool] = [:]
    private let lockReal = NSLock()

    /// ¿Es una palabra real (español o inglés)? comunes.txt sólo tiene las que USÁS por escrito;
    /// "veraz" no estaba y la corrección la convertía en "Verus". Se consulta el corrector de macOS.
    func esPalabraReal(_ w: String) -> Bool {
        let m = Glosario.minus(w)
        if comunes.contains(m) { return true }
        if formaPorPlano[Glosario.plano(w)] != nil && !w.contains(" ") { return false }   // es un término tuyo
        lockReal.lock(); if let c = cacheReal[m] { lockReal.unlock(); return c }; lockReal.unlock()
        let consultar: () -> Bool = {
            let sc = NSSpellChecker.shared
            let l = w.lowercased()
            func existe(_ x: String, _ idioma: String) -> Bool {
                sc.checkSpelling(of: x, startingAt: 0, language: idioma, wrap: false,
                                 inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
            }
            if existe(l, "es") || existe(l, "en") { return true }
            // voseo ("recordás", "revisá", "tenés"): el corrector no lo conoce; vale si existe el infinitivo
            for (fin, inf) in [("ás", "ar"), ("és", "er"), ("ís", "ir"), ("á", "ar"), ("é", "er"), ("í", "ir")] where l.hasSuffix(fin) {
                if existe(String(l.dropLast(fin.count)) + inf, "es") { return true }
            }
            return false
        }
        let r = Thread.isMainThread ? consultar() : DispatchQueue.main.sync(execute: consultar)
        lockReal.lock(); cacheReal[m] = r; lockReal.unlock()
        return r
    }

    /// Palabras de 4+ letras que no existen (ni español, ni inglés, ni tu vocabulario):
    /// "Medreview", "GONGOPEENCOS". Sirve para notar cuándo Whisper inventó.
    func inventadas(_ t: String) -> Int {
        t.split(whereSeparator: { !$0.isLetter }).map(String.init).filter { w in
            w.count >= 4 && formaPorPlano[Glosario.plano(w)] == nil && !esPalabraReal(w)
        }.count
    }

    // MARK: normalización

    static func minus(_ s: String) -> String { s.lowercased().folding(options: .diacriticInsensitive, locale: nil) }
    static func plano(_ s: String) -> String { minus(s).filter { $0.isLetter || $0.isNumber } }

    /// Clave "de cómo suena", tolerante a cómo Whisper deforma nombres en boca hispana:
    /// v/w/b iguales, c/k/q iguales, z/s iguales, h muda, dobles colapsadas.
    static func fonetica(_ s: String) -> String {
        var t = plano(s)
        let reglas: [(String, String)] = [
            ("ph", "f"), ("ck", "k"), ("qu", "k"), ("q", "k"), ("ce", "se"), ("ci", "si"), ("cy", "si"),
            ("c", "k"), ("z", "s"), ("x", "ks"), ("w", "b"), ("v", "b"), ("ge", "je"), ("gi", "ji"),
            ("h", ""), ("y", "i"), ("ee", "i"), ("ea", "i"), ("oo", "u"), ("ou", "u"),
        ]
        for (a, b) in reglas { t = t.replacingOccurrences(of: a, with: b) }
        var out = ""
        for ch in t where out.last != ch { out.append(ch) }
        return out
    }

    static func similitud(_ a: String, _ b: String) -> Double {
        let x = Array(a), y = Array(b)
        if x.isEmpty || y.isEmpty { return 0 }
        var prev = Array(0...y.count), cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            for j in 1...y.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return 1 - Double(prev[y.count]) / Double(max(x.count, y.count))
    }
}
