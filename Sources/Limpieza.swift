import AppKit

/// Limpia el habla para que se lea como texto escrito. Reglas fijas, sin LLM, y con freno:
/// sólo toca patrones que en texto escrito no existen ("eh…", "que que", "revisa lo.").
/// Se apaga desde el menú. `eval/falsos.py --limpiar` verifica que no rompa texto normal.
enum Limpieza {
    /// Resultado: el texto y si quedó "abierto" (terminaba en "…": la frase sigue en la próxima).
    static func limpiar(_ entrada: String) -> (texto: String, abierta: Bool) {
        var s = entrada.trimmingCharacters(in: .whitespaces)
        let abierta = s.hasSuffix("...") || s.hasSuffix("…")

        // 1. muletillas sueltas: eh, ehh, em, emm, mmm (con o sin "…" / ",")
        s = reemplazar(s, "(^|[\\s,¿¡])(?:[Ee]h+|[Ee]m+|mm+)(?:\\.\\.\\.|…|,)?(?=[\\s.,?!]|$)", "$1")
        // 2. "…" de duda entre palabras → espacio; al final se saca (la frase sigue)
        s = reemplazar(s, "\\s*(?:\\.\\.\\.|…)\\s*(?=[\\p{L}\\p{N}¿¡])", " ")
        s = reemplazar(s, "\\s*(?:\\.\\.\\.|…)\\s*$", "")
        // 3. tartamudeo de palabras de función: "que que" → "que"
        s = reemplazar(s, "(?i)\\b(que|de|el|la|los|las|y|en|un|una|es|se|lo|le|para|por|con|como|the|to|of|and|is)(\\s+\\1\\b)+", "$1")
        // 3b. arranque repetido con coma: "Entonces, Entonces se trata" → "Entonces se trata"
        //     (no "no, no" ni "sí, sí": ésos son énfasis)
        //     sólo al COMIENZO de la frase: "Claude, Claude Code" en medio es legítimo
        s = reemplazar(s, "(?i)^(?!no\\b|sí\\b|si\\b|ya\\b|muy\\b)(\\p{L}{3,}),?\\s+\\1\\b", "$1")
        // 4. pronombre separado del verbo al final de la cláusula: "revisa lo." → "revísalo."
        s = juntarEncliticos(s)
        // espacios y comas que quedaron colgando
        s = reemplazar(s, "\\s+([,.;:?!])", "$1")
        s = reemplazar(s, "(?<=\\p{L}),(?=\\p{Ll}{2,}\\b)", ", ")
        s = reemplazar(s, "^[\\s,]+", "")
        s = reemplazar(s, ",\\s*([.?!])", "$1")
        s = reemplazar(s, "\\s{2,}", " ").trimmingCharacters(in: .whitespaces)
        // si lo primero quedó en minúscula por sacar la muletilla ("Eh, bueno" → "bueno"), se sube
        if let f = s.first, entrada.first?.isUppercase == true, f.isLowercase {
            s = f.uppercased() + s.dropFirst()
        }
        return (s, abierta)
    }

    private static let noVerbos: Set<String> = ["para", "como", "todo", "toda", "nada", "algo", "solo", "sólo", "sobre",
        "entre", "hasta", "desde", "pero", "porque", "cuando", "donde", "aunque", "según", "contra", "hacia", "sin", "con",
        "que", "qué", "por", "los", "las", "una", "uno", "eso", "esto", "esa", "ese", "aquí", "ahí", "allí", "así"]
    private static let imperativosCortos: Set<String> = ["haz", "di", "pon", "ten", "ven", "sal", "ve", "da", "dame", "dime"]
    private static let encliticos = ["lo", "la", "los", "las", "le", "les", "me", "te", "se", "nos"]

    private static func juntarEncliticos(_ s: String) -> String {
        let re = try! NSRegularExpression(pattern: "\\b([\\p{L}]{3,}) (lo|la|los|las|le|les|me|te|se|nos)(?=\\s*(?:[.,;:?!]|$))")
        var out = s
        for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
            guard let r = Range(m.range, in: s), let rv = Range(m.range(at: 1), in: s), let rc = Range(m.range(at: 2), in: s)
            else { continue }
            let verbo = String(s[rv]), cl = String(s[rc])
            // el verbo tiene que ser español ("for me" no es "forme") y no una preposición
            guard encliticos.contains(cl), !noVerbos.contains(verbo.lowercased()), conocida(verbo.lowercased()),
                  let unido = formaValida(verbo + cl) else { continue }
            // sólo formas que de verdad son verbo + pronombre: infinitivo ("cargarse"), imperativo
            // con tilde nueva ("revísalo", "ábrela") o imperativo corto ("hazlo"). "erala" no.
            let v = verbo.lowercased()
            let infinitivo = v.hasSuffix("ar") || v.hasSuffix("er") || v.hasSuffix("ir")
            let tildeNueva = unido.contains(where: { "áéíóú".contains($0) }) && !v.contains(where: { "áéíóú".contains($0) })
            let yaConTilde = v.contains(where: { "áéíóú".contains($0) })   // "pásame lo" → "pásamelo"
            guard infinitivo || tildeNueva || yaConTilde || imperativosCortos.contains(v) else { continue }
            let final = verbo.first!.isUppercase ? unido.prefix(1).uppercased() + unido.dropFirst() : unido
            out.replaceSubrange(r, with: final)
        }
        return out
    }

    /// La forma que el corrector en español acepta: tal cual o con tilde en alguna vocal.
    /// ("revisalo" no existe, "revísalo" sí). Si ninguna existe, no se junta.
    static func formaValida(_ w: String) -> String? {
        let base = w.lowercased()
        if conocida(base) && base.count > 4 { return base }
        let tildes: [Character: Character] = ["a": "á", "e": "é", "i": "í", "o": "ó", "u": "ú"]
        let cs = Array(base)
        guard !cs.contains(where: { "áéíóú".contains($0) }) else { return conocida(base) ? base : nil }
        for i in cs.indices.reversed() {
            if let t = tildes[cs[i]] {
                var v = cs; v[i] = t
                let cand = String(v)
                if conocida(cand) { return cand }
            }
        }
        return nil
    }

    private static func conocida(_ w: String) -> Bool {
        let leer = {
            NSSpellChecker.shared.checkSpelling(of: w, startingAt: 0, language: "es", wrap: false,
                                                inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
        }
        return Thread.isMainThread ? leer() : DispatchQueue.main.sync(execute: leer)
    }

    private static func reemplazar(_ s: String, _ patron: String, _ por: String) -> String {
        guard let re = try? NSRegularExpression(pattern: patron) else { return s }
        return re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: por)
    }
}
